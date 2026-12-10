# SPDX-License-Identifier: MIT
"""Resumable sequencing for Asahi-owned stage-1 mutations."""

from dataclasses import dataclass
import json
import os
import secrets
import stat
from omarchy_image import timing


class Stage1Error(RuntimeError):
    pass


class AmbiguousMutationState(Stage1Error):
    pass


@dataclass(frozen=True)
class Stage:
    event: str
    checkpoint_identifier: str
    checkpoint_phase: str
    adapter_method: str
    retryable_before_checkpoint: bool = False


STAGES = (
    Stage(
        event="apfs_preparation_started",
        checkpoint_identifier="apfs-target-prepared",
        checkpoint_phase="apfs_preparation",
        adapter_method="prepare_target",
    ),
    Stage(
        event="stub_and_esp_started",
        checkpoint_identifier="stub-and-esp-installed",
        checkpoint_phase="stub_and_esp",
        adapter_method="install_stub_and_esp",
    ),
    Stage(
        event="recovery_handoff_started",
        checkpoint_identifier="recovery-handoff-prepared",
        checkpoint_phase="awaiting_recovery",
        adapter_method="prepare_recovery_handoff",
        retryable_before_checkpoint=True,
    ),
)

# Replacing an existing install removes its partitions first; every later
# stage is the normal free-extent flow. The removal has its own intent
# event and checkpoint so an interruption between "started" and "removed"
# is an ambiguous state that is never replayed.
REPLACE_STAGES = (
    Stage(
        event="existing_removal_started",
        checkpoint_identifier="existing-install-removed",
        checkpoint_phase="existing_removal",
        adapter_method="remove_existing_install",
    ),
) + STAGES


def stages_for(plan):
    if getattr(plan, "candidate_kind", None) == "replace":
        return REPLACE_STAGES
    return STAGES


_MAX_ROLLBACK_JOURNAL_BYTES = 16 * 1024 * 1024


def _rollback_uncommitted_event(journal, event_name):
    """Atomically roll back a single uncommitted apfs_preparation_started event.

    Preserves the exact original first 3 read-only lines (inspection,
    inventory, plan) byte-for-byte with 0o600 permissions so Swift's
    `journalProvesNoMutation` reports an unchanged disk and same-size retries
    preserve the exact 8-line recovery-retry and 10-line completion transcript
    invariants.

    Returns:
      - "not_rolled_back": preconditions failed or an I/O error occurred before
        `os.replace`, leaving both the 4-line file on disk and in-memory
        `journal` untouched (fail closed).
      - "rolled_back": `os.replace` published the 3-line file, in-memory
        `journal` was updated immediately, and parent directory `fsync` succeeded.
      - "rolled_back_unflushed_dir": `os.replace` published the 3-line file and
        in-memory `journal` was updated to match, while the post-rename parent
        directory `open`/`fsync` raised `OSError`.
    """
    if (
        getattr(journal, "completion_outcome", None) is not None
        or getattr(journal, "checkpoints", None)
        or getattr(journal, "events", None) != {event_name}
    ):
        return "not_rolled_back"
    records = getattr(journal, "records", None)
    if (
        not isinstance(records, list)
        or len(records) != 4
        or [item.get("type") for item in records]
        != ["inspection", "inventory", "plan", "event"]
        or records[3].get("payload", {}).get("name") != event_name
    ):
        return "not_rolled_back"
    journal_path = getattr(journal, "path", None)
    if not isinstance(journal_path, str) or not journal_path:
        return "not_rolled_back"

    parent = os.path.dirname(journal_path) or "."
    created_tmp_path = None
    try:
        open_flags = (
            os.O_RDONLY
            | getattr(os, "O_NOFOLLOW", 0)
            | getattr(os, "O_CLOEXEC", 0)
        )
        dest_fd = os.open(journal_path, open_flags)
        try:
            dest_stat = os.fstat(dest_fd)
            if (
                not stat.S_ISREG(dest_stat.st_mode)
                or dest_stat.st_uid != os.geteuid()
                or dest_stat.st_mode & 0o077
                or dest_stat.st_size > _MAX_ROLLBACK_JOURNAL_BYTES
            ):
                return "not_rolled_back"
            chunks = []
            total = 0
            while True:
                chunk = os.read(dest_fd, 65536)
                if not chunk:
                    break
                total += len(chunk)
                if total > _MAX_ROLLBACK_JOURNAL_BYTES:
                    return "not_rolled_back"
                chunks.append(chunk)
        finally:
            os.close(dest_fd)

        raw_bytes = b"".join(chunks)
        if not raw_bytes.endswith(b"\n"):
            return "not_rolled_back"
        raw_parts = raw_bytes[:-1].split(b"\n")
        if len(raw_parts) != 4:
            return "not_rolled_back"
        parsed_disk_records = [
            json.loads(line.decode("utf-8")) for line in raw_parts
        ]
        if parsed_disk_records != records:
            return "not_rolled_back"
        kept_bytes = b"\n".join(raw_parts[:3]) + b"\n"

        tmp_flags = (
            os.O_WRONLY
            | os.O_CREAT
            | os.O_EXCL
            | getattr(os, "O_NOFOLLOW", 0)
            | getattr(os, "O_CLOEXEC", 0)
        )
        candidate_tmp_path = os.path.join(
            parent,
            f".{os.path.basename(journal_path)}.rollback.{os.getpid()}.{secrets.token_hex(6)}",
        )
        fd = os.open(candidate_tmp_path, tmp_flags, 0o600)
        created_tmp_path = candidate_tmp_path
        try:
            os.fchmod(fd, 0o600)
            view = memoryview(kept_bytes)
            written = 0
            while written < len(view):
                chunk = os.write(fd, view[written:])
                if chunk <= 0:
                    raise OSError("short rollback write")
                written += chunk
            os.fsync(fd)
        finally:
            os.close(fd)
        os.replace(created_tmp_path, journal_path)
        created_tmp_path = None
    except (OSError, UnicodeDecodeError, ValueError):
        if created_tmp_path is not None:
            try:
                os.unlink(created_tmp_path)
            except OSError:
                pass
        return "not_rolled_back"

    # Rename is the publication boundary: keep in-memory state aligned with the
    # published 3-line journal even if the subsequent directory fsync fails.
    records.pop()
    journal.events.discard(event_name)

    try:
        dir_flags = (
            os.O_RDONLY
            | getattr(os, "O_DIRECTORY", 0)
            | getattr(os, "O_NOFOLLOW", 0)
            | getattr(os, "O_CLOEXEC", 0)
        )
        dir_fd = os.open(parent, dir_flags)
        try:
            os.fsync(dir_fd)
        finally:
            os.close(dir_fd)
    except OSError:
        return "rolled_back_unflushed_dir"

    return "rolled_back"


def run_stage1(plan, journal, adapter):
    """Run each mutation once, or return an already completed outcome."""
    completed = validate_stage1_resume(plan, journal)
    if completed is not None:
        return completed

    # The privileged helper runs with umask 077 so nothing it creates is
    # readable by other users. The stub volume and its ESP are not the
    # helper's private state: macOS and the unprivileged inspection that
    # precedes every later install enumerate them, and a stub whose
    # System/Library/CoreServices is 700 makes that enumeration fail with
    # "permission denied" (omarchy.9/.10 shipped that way and could not
    # offer Replace). Files that must stay private are written with an
    # explicit mode, so the standard umask is right for everything else.
    os.umask(0o022)

    if callable(getattr(type(adapter), "bind_receipts", None)):
        adapter.bind_receipts(journal.store_receipt)

    preflight_stage = (
        adapter.preflight_stage
        if callable(getattr(type(adapter), "preflight_stage", None))
        else None
    )
    consume_clean_abort = (
        adapter.consume_clean_abort
        if callable(getattr(type(adapter), "consume_clean_abort", None))
        else None
    )

    for stage in stages_for(plan):
        if stage.checkpoint_identifier in journal.checkpoints:
            continue

        if preflight_stage is not None:
            preflight_stage(stage.adapter_method, plan)

        appended_intent = not journal.has_event(stage.event)
        if appended_intent:
            journal.event(stage.event)
        operation = getattr(adapter, stage.adapter_method, None)
        if operation is None or not callable(operation):
            raise Stage1Error(
                f"adapter does not implement {stage.adapter_method}"
            )
        try:
            with timing(stage.adapter_method):
                evidence = operation(plan)
        except BaseException:
            if (
                appended_intent
                and stage.event == "apfs_preparation_started"
                and consume_clean_abort is not None
                and consume_clean_abort(stage.adapter_method, plan)
            ):
                _rollback_uncommitted_event(journal, stage.event)
            raise
        if not isinstance(evidence, bytes) or not evidence:
            raise Stage1Error(
                f"{stage.adapter_method} returned invalid evidence"
            )
        journal.checkpoint(
            stage.checkpoint_identifier,
            stage.checkpoint_phase,
            evidence,
        )

    _require_all_checkpoints(plan, journal)
    journal.completion("awaiting_recovery")
    return "awaiting_recovery"


def retry_recovery_authorization(plan, journal, adapter):
    """Validate a completed stage-one checkpoint and retry only bless."""
    if journal.plan_digest != plan.plan_digest:
        raise Stage1Error("journal plan does not match admitted plan")
    stages = stages_for(plan)
    required_events = {stage.event for stage in stages}
    required_checkpoints = {
        stage.checkpoint_identifier for stage in stages
    } - {"recovery-handoff-prepared"}
    if (
        journal.completion_outcome is not None
        or journal.events != required_events
        or set(journal.checkpoints) != required_checkpoints
    ):
        raise Stage1Error(
            "Recovery retry requires completed stage-one installation"
        )

    validator = getattr(
        adapter,
        "validate_installed_checkpoint",
        None,
    )
    recovery = getattr(adapter, "prepare_recovery_handoff", None)
    if not callable(validator) or not callable(recovery):
        raise Stage1Error("adapter does not implement Recovery retry")

    validator(
        plan,
        journal.checkpoint_evidence("apfs-target-prepared"),
        journal.checkpoint_evidence("stub-and-esp-installed"),
    )
    evidence = recovery(plan)
    if not isinstance(evidence, bytes) or not evidence:
        raise Stage1Error(
            "prepare_recovery_handoff returned invalid evidence"
        )
    journal.checkpoint(
        "recovery-handoff-prepared",
        "awaiting_recovery",
        evidence,
    )
    journal.completion("awaiting_recovery")
    return "awaiting_recovery"


def validate_stage1_resume(plan, journal):
    """Validate resume state before adapter preflight or mutation."""
    if journal.plan_digest != plan.plan_digest:
        raise Stage1Error("journal plan does not match admitted plan")
    if journal.completion_outcome is not None:
        if journal.completion_outcome != "awaiting_recovery":
            raise Stage1Error("unexpected stage-1 completion")
        _require_all_checkpoints(plan, journal)
        return journal.completion_outcome

    for stage in stages_for(plan):
        completed = stage.checkpoint_identifier in journal.checkpoints
        started = journal.has_event(stage.event)
        if completed:
            if not started:
                raise Stage1Error("checkpoint is missing its intent record")
            continue
        if started and not stage.retryable_before_checkpoint:
            raise AmbiguousMutationState(
                f"{stage.event} has no completion checkpoint"
            )
    return None


def _require_all_checkpoints(plan, journal):
    missing = [
        stage.checkpoint_identifier
        for stage in stages_for(plan)
        if stage.checkpoint_identifier not in journal.checkpoints
    ]
    if missing:
        raise Stage1Error(
            "stage-1 completion is missing checkpoints: "
            + ",".join(missing)
        )
