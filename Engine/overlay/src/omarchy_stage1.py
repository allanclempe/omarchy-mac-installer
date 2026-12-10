import os
# SPDX-License-Identifier: MIT
"""Resumable sequencing for Asahi-owned stage-1 mutations."""

from dataclasses import dataclass
import inspect
from pathlib import Path
import re
import stat
import subprocess
import sys
from omarchy_image import timing


LAST_INSTALL_BOOT_SESSION_FILE = "last-install-boot-session"
PREVIOUS_INSTALL_BOOT_SESSION_FILE = "previous-install-boot-session"
EXECUTION_JOURNALS_DIRNAME = "execution-journals"
BOOT_TIME_PATTERN = re.compile(r"sec\s*=\s*(\d+)\s*,\s*usec\s*=\s*(\d+)")
BOOT_SESSION_UUID_PATTERN = re.compile(
    r"^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$"
)
DISK_IDENTITY_DIGEST_PATTERN = re.compile(r"^sha256:[0-9a-f]{64}$")
MAX_MARKER_BYTES = 256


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


def is_stranded_apfs_preparation(journal):
    """True only when a journal stopped at apfs_preparation_started with no checkpoint."""
    return (
        getattr(journal, "plan_payload", None) is not None
        and getattr(journal, "completion_outcome", None) is None
        and getattr(journal, "events", None) == {"apfs_preparation_started"}
        and not getattr(journal, "checkpoints", None)
    )


def _is_mutating_apfs_resize_line(command_line):
    tokens = command_line.split()
    if len(tokens) < 5:
        return False
    if tokens[0] not in ("diskutil", "/usr/sbin/diskutil"):
        return False
    idx = 1
    if idx < len(tokens) and tokens[idx].lower() == "quiet":
        idx += 1
    if len(tokens) < idx + 4:
        return False
    if tokens[idx].lower() not in ("apfs", "ap"):
        return False
    if tokens[idx + 1].lower() != "resizecontainer":
        return False
    store = tokens[idx + 2]
    if store.startswith("/dev/"):
        store = store[5:]
    if not store:
        return False
    # Only the size operand (immediately after the device) selects read-only
    # limits mode; later arguments may legitimately name a new partition
    # "limits" in a mutating resizeContainer command.
    size_operand = tokens[idx + 3]
    if size_operand.lower() == "limits":
        return False
    return True


def _default_run_ps():
    result = subprocess.run(
        ["/bin/ps", "-axo", "args="],
        capture_output=True,
        text=True,
        check=False,
        timeout=15,
    )
    if result.returncode != 0:
        raise OSError(f"ps exited with status {result.returncode}")
    return result.stdout


def has_active_apfs_resize_process(run_ps=None):
    """Return True if a mutating diskutil apfs resizeContainer is active; fail closed on error."""
    reader = _default_run_ps if run_ps is None else run_ps
    try:
        output = reader()
    except (OSError, subprocess.SubprocessError, ValueError, TypeError):
        return True
    if not isinstance(output, str) or not output.strip():
        return True
    return any(
        _is_mutating_apfs_resize_line(line)
        for line in output.splitlines()
        if line.strip()
    )


def _normalize_boot_session_uuid(raw):
    if not isinstance(raw, str):
        return None
    value = raw.strip()
    if BOOT_SESSION_UUID_PATTERN.fullmatch(value) is None:
        return None
    return value.upper()


def _read_boot_session_uuid():
    result = subprocess.run(
        ["/usr/sbin/sysctl", "-n", "kern.bootsessionuuid"],
        capture_output=True,
        text=True,
        check=False,
        timeout=15,
    )
    if result.returncode != 0:
        raise OSError(f"sysctl kern.bootsessionuuid exited with {result.returncode}")
    normalized = _normalize_boot_session_uuid(result.stdout)
    if normalized is None:
        raise ValueError("invalid kern.bootsessionuuid")
    return normalized


def _read_boot_time():
    result = subprocess.run(
        ["/usr/sbin/sysctl", "-n", "kern.boottime"],
        capture_output=True,
        text=True,
        check=False,
        timeout=15,
    )
    if result.returncode != 0:
        raise OSError(f"sysctl kern.boottime exited with {result.returncode}")
    match = BOOT_TIME_PATTERN.search(result.stdout)
    if match is None:
        raise ValueError("invalid kern.boottime")
    seconds = int(match.group(1))
    microseconds = int(match.group(2))
    if seconds <= 0 or microseconds < 0 or microseconds >= 1_000_000:
        raise ValueError("invalid kern.boottime range")
    return seconds + (microseconds / 1_000_000.0)


def _read_marker_file(path, *, allow_absent_sentinel=False):
    flags = os.O_RDONLY
    if hasattr(os, "O_CLOEXEC"):
        flags |= os.O_CLOEXEC
    if hasattr(os, "O_NOFOLLOW"):
        flags |= os.O_NOFOLLOW
    if hasattr(os, "O_NONBLOCK"):
        flags |= os.O_NONBLOCK
    try:
        descriptor = os.open(path, flags)
    except FileNotFoundError:
        return ("absent", None)
    except OSError:
        return ("unreadable", None)
    try:
        details = os.fstat(descriptor)
        if (
            not stat.S_ISREG(details.st_mode)
            or details.st_size <= 0
            or details.st_size > MAX_MARKER_BYTES
        ):
            return ("unreadable", None)
        data = os.read(descriptor, MAX_MARKER_BYTES + 1)
        if len(data) != details.st_size:
            return ("unreadable", None)
        value = data.decode("utf-8").strip()
        if allow_absent_sentinel and value == "absent":
            return ("present", "absent")
        normalized = _normalize_boot_session_uuid(value)
        if normalized is None:
            return ("unreadable", None)
        return ("present", normalized)
    except (OSError, UnicodeDecodeError):
        return ("unreadable", None)
    finally:
        os.close(descriptor)


def _read_disk_identity_file(path):
    flags = os.O_RDONLY
    if hasattr(os, "O_CLOEXEC"):
        flags |= os.O_CLOEXEC
    if hasattr(os, "O_NOFOLLOW"):
        flags |= os.O_NOFOLLOW
    if hasattr(os, "O_NONBLOCK"):
        flags |= os.O_NONBLOCK
    try:
        descriptor = os.open(path, flags)
    except FileNotFoundError:
        return ("absent", None)
    except OSError:
        return ("unreadable", None)
    try:
        details = os.fstat(descriptor)
        if (
            not stat.S_ISREG(details.st_mode)
            or details.st_size <= 0
            or details.st_size > MAX_MARKER_BYTES
        ):
            return ("unreadable", None)
        data = os.read(descriptor, MAX_MARKER_BYTES + 1)
        if len(data) != details.st_size:
            return ("unreadable", None)
        value = data.decode("utf-8").strip()
        if DISK_IDENTITY_DIGEST_PATTERN.fullmatch(value) is None:
            return ("unreadable", None)
        return ("present", value)
    except (OSError, UnicodeDecodeError):
        return ("unreadable", None)
    finally:
        os.close(descriptor)


def _atomic_write_sidecar(path, content, *, error_message):
    temp_path = f"{path}.new"
    payload = (content + "\n").encode("utf-8")
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL
    if hasattr(os, "O_CLOEXEC"):
        flags |= os.O_CLOEXEC
    if hasattr(os, "O_NOFOLLOW"):
        flags |= os.O_NOFOLLOW
    try:
        try:
            os.unlink(temp_path)
        except FileNotFoundError:
            pass
        descriptor = os.open(temp_path, flags, 0o600)
        try:
            written = 0
            while written < len(payload):
                count = os.write(descriptor, payload[written:])
                if count <= 0:
                    raise OSError("short sidecar write")
                written += count
            os.fsync(descriptor)
        finally:
            os.close(descriptor)
        os.replace(temp_path, path)
        dir_fd = os.open(os.path.dirname(path) or ".", os.O_RDONLY)
        try:
            os.fsync(dir_fd)
        finally:
            os.close(dir_fd)
    except OSError as error:
        try:
            os.unlink(temp_path)
        except OSError:
            pass
        raise Stage1Error(error_message) from error


def _write_journal_disk_identity(journal_path, digest):
    if (
        not isinstance(digest, str)
        or DISK_IDENTITY_DIGEST_PATTERN.fullmatch(digest) is None
    ):
        raise Stage1Error("invalid disk identity digest")
    if not isinstance(journal_path, str) or not journal_path:
        return
    _atomic_write_sidecar(
        f"{journal_path}.disk-identity",
        digest,
        error_message="could not record disk identity before mutation",
    )


def _write_journal_boot_session(
    journal_path,
    *,
    read_boot_session_uuid=None,
    require_durable=False,
):
    """Durably stamp <journal_path>.boot-session with the current boot UUID."""
    if not isinstance(journal_path, str) or not journal_path:
        if require_durable:
            raise Stage1Error("could not record boot session before mutation")
        return
    marker_path = f"{journal_path}.boot-session"
    must_succeed = (
        require_durable
        or sys.platform == "darwin"
        or os.path.lexists(marker_path)
    )
    uuid_reader = (
        _read_boot_session_uuid
        if read_boot_session_uuid is None
        else read_boot_session_uuid
    )
    try:
        current_uuid = _normalize_boot_session_uuid(uuid_reader())
        if current_uuid is None:
            raise ValueError("invalid boot session UUID")
    except (OSError, subprocess.SubprocessError, ValueError, TypeError) as error:
        if must_succeed:
            raise Stage1Error(
                "could not record boot session before mutation"
            ) from error
        return

    try:
        _atomic_write_sidecar(
            marker_path,
            current_uuid,
            error_message="could not record boot session before mutation",
        )
    except Stage1Error:
        if must_succeed:
            raise


def has_rebooted_since_interrupted_attempt(
    journal_path,
    *,
    read_boot_session_uuid=None,
    read_boot_time=None,
):
    """Prove the Mac rebooted since the interrupted attempt; always fail closed."""
    if not isinstance(journal_path, str) or not journal_path:
        return False
    uuid_reader = (
        _read_boot_session_uuid
        if read_boot_session_uuid is None
        else read_boot_session_uuid
    )
    try:
        current_uuid = _normalize_boot_session_uuid(uuid_reader())
    except (OSError, subprocess.SubprocessError, ValueError, TypeError):
        return False
    if current_uuid is None:
        return False

    # 1. Per-journal boot-session marker written right before prepare_target.
    journal_marker_state, journal_marker_value = _read_marker_file(
        f"{journal_path}.boot-session"
    )
    if journal_marker_state == "present":
        return journal_marker_value != current_uuid
    if journal_marker_state == "unreadable":
        return False

    # 2. Helper working-directory boot-session markers (PR 1 helper).
    # Helper-wide markers are NOT bound to a specific journal, so they can only
    # reject same-boot or corrupt states — never authorize a retry without ALSO
    # verifying kern.boottime > newest_mtime across execution-journals/.
    journal_dir = Path(journal_path).parent
    if journal_dir.name == EXECUTION_JOURNALS_DIRNAME:
        working_dir = journal_dir.parent
        prev_state, prev_value = _read_marker_file(
            str(working_dir / PREVIOUS_INSTALL_BOOT_SESSION_FILE),
            allow_absent_sentinel=True,
        )
        if prev_state == "unreadable":
            return False
        if prev_state == "present":
            if prev_value != "absent" and prev_value == current_uuid:
                return False
        else:
            last_state, last_value = _read_marker_file(
                str(working_dir / LAST_INSTALL_BOOT_SESSION_FILE)
            )
            if last_state == "unreadable":
                return False
            if last_state == "present" and last_value == current_uuid:
                return False

    # 3. Journal-bound mtime proof (required whenever the per-journal marker is
    # absent): require kern.boottime > newest mtime across any file in the
    # journal directory (including .performance.jsonl).
    time_reader = _read_boot_time if read_boot_time is None else read_boot_time
    try:
        boot_time = time_reader()
    except (OSError, subprocess.SubprocessError, ValueError, TypeError):
        return False
    if (
        isinstance(boot_time, bool)
        or not isinstance(boot_time, (int, float))
        or boot_time <= 0
    ):
        return False

    try:
        dir_stat = os.lstat(journal_dir)
        if not stat.S_ISDIR(dir_stat.st_mode):
            return False
        entries = os.listdir(journal_dir)
        if not entries:
            return False
        newest_mtime = None
        for entry in entries:
            entry_stat = os.lstat(os.path.join(journal_dir, entry))
            mtime = entry_stat.st_mtime_ns / 1_000_000_000.0
            if newest_mtime is None or mtime > newest_mtime:
                newest_mtime = mtime
    except OSError:
        return False
    if newest_mtime is None:
        return False
    return boot_time > newest_mtime


def _live_candidate_admits_plan(plan_payload, live_inventory):
    candidates = live_inventory.get("candidates")
    if not isinstance(candidates, list):
        return False
    kind = plan_payload.get("candidate_kind")
    source = plan_payload.get("source_identifier")
    offset = plan_payload.get("offset_bytes")
    length = plan_payload.get("length_bytes")
    if (
        kind not in ("free", "resize")
        or not isinstance(source, str)
        or not source
        or isinstance(offset, bool)
        or not isinstance(offset, int)
        or isinstance(length, bool)
        or not isinstance(length, int)
        or length <= 0
    ):
        return False
    matches = [
        item
        for item in candidates
        if isinstance(item, dict)
        and item.get("kind") == kind
        and item.get("source_identifier") == source
    ]
    if len(matches) != 1:
        return False
    candidate = matches[0]
    try:
        cand_offset = candidate["offset_bytes"]
        cand_length = candidate["length_bytes"]
        min_install = candidate["minimum_install_bytes"]
        min_container = candidate["minimum_container_bytes"]
    except KeyError:
        return False
    if any(
        isinstance(val, bool) or not isinstance(val, int) or val < 0
        for val in (cand_offset, cand_length, min_install, min_container)
    ):
        return False
    if length < min_install:
        return False
    if kind == "free":
        return offset == cand_offset and length <= cand_length
    if cand_length < min_container:
        return False
    expected_offset = cand_offset + cand_length - length
    return offset == expected_offset and length <= (cand_length - min_container)


def _can_retry_unchanged_apfs_preparation(
    plan,
    journal,
    *,
    live_inventory,
    has_active_resize,
    has_rebooted,
):
    """Allow retrying apfs_preparation_started only when all 5 fail-closed gates hold."""
    if not is_stranded_apfs_preparation(journal):
        return False
    plan_payload = journal.plan_payload
    plan_kind = getattr(plan, "candidate_kind", plan_payload.get("candidate_kind"))
    if plan_kind not in ("free", "resize") or plan_payload.get("candidate_kind") != plan_kind:
        return False

    recorded_inventory = getattr(journal, "inventory_payload", None)
    if not isinstance(recorded_inventory, dict) or not isinstance(live_inventory, dict):
        return False
    recorded_store = recorded_inventory.get("system_store_identifier")
    recorded_layout = recorded_inventory.get("layout_digest")
    live_store = live_inventory.get("system_store_identifier")
    live_layout = live_inventory.get("layout_digest")
    if (
        not isinstance(recorded_store, str)
        or not recorded_store
        or not isinstance(recorded_layout, str)
        or not recorded_layout
        or live_store != recorded_store
        or live_layout != recorded_layout
        or plan_payload.get("store_identifier") != live_store
        or plan_payload.get("layout_digest") != live_layout
    ):
        return False
    if (
        getattr(plan, "store_identifier", live_store) != live_store
        or getattr(plan, "layout_digest", live_layout) != live_layout
    ):
        return False
    if not _live_candidate_admits_plan(plan_payload, live_inventory):
        return False

    active_checker = (
        has_active_apfs_resize_process
        if has_active_resize is None
        else has_active_resize
    )
    try:
        if active_checker():
            return False
    except Exception:
        return False

    reboot_checker = (
        has_rebooted_since_interrupted_attempt
        if has_rebooted is None
        else has_rebooted
    )
    try:
        if not reboot_checker(getattr(journal, "path", None)):
            return False
    except Exception:
        return False

    return True


_MISSING_ATTRIBUTE = object()


def _optional_adapter_hook(adapter, name):
    try:
        instance_dict = object.__getattribute__(adapter, "__dict__")
    except AttributeError:
        instance_dict = None
    if isinstance(instance_dict, dict) and name in instance_dict:
        value = instance_dict[name]
        return value if callable(value) else None
    static = inspect.getattr_static(adapter, name, _MISSING_ATTRIBUTE)
    if static is _MISSING_ATTRIBUTE:
        return None
    if hasattr(static, "__get__"):
        try:
            value = static.__get__(adapter, type(adapter))
        except AttributeError:
            return None
        return value if callable(value) else None
    return static if callable(static) else None


def _stage_preflight(adapter):
    return _optional_adapter_hook(adapter, "preflight_stage")


def _stage_disk_identity(adapter):
    return _optional_adapter_hook(adapter, "disk_identity_digest")


def run_stage1(
    plan,
    journal,
    adapter,
    *,
    live_inventory=None,
    allow_unchanged_apfs_retry=False,
    has_active_resize=None,
    has_rebooted=None,
):
    """Run each mutation once, or return an already completed outcome."""
    completed = validate_stage1_resume(
        plan,
        journal,
        live_inventory=live_inventory,
        allow_unchanged_apfs_retry=allow_unchanged_apfs_retry,
        has_active_resize=has_active_resize,
        has_rebooted=has_rebooted,
    )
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

    preflight_stage = _stage_preflight(adapter)
    disk_identity = _stage_disk_identity(adapter)
    journal_path = getattr(journal, "path", None)

    for stage in stages_for(plan):
        if stage.checkpoint_identifier in journal.checkpoints:
            continue

        if preflight_stage is not None:
            preflight_stage(stage.adapter_method, plan)

        is_apfs_retry = (
            stage.event == "apfs_preparation_started"
            and allow_unchanged_apfs_retry
            and journal.has_event(stage.event)
        )
        live_disk_identity = None
        if stage.event == "apfs_preparation_started":
            if is_apfs_retry and disk_identity is None:
                raise AmbiguousMutationState(
                    "apfs_preparation_started has no completion checkpoint"
                )
            if disk_identity is not None:
                live_disk_identity = disk_identity(plan)
                if (
                    not isinstance(live_disk_identity, str)
                    or DISK_IDENTITY_DIGEST_PATTERN.fullmatch(live_disk_identity) is None
                ):
                    raise Stage1Error("invalid disk identity digest")
                if is_apfs_retry:
                    if not isinstance(journal_path, str) or not journal_path:
                        raise AmbiguousMutationState(
                            "apfs_preparation_started has no completion checkpoint"
                        )
                    recorded_state, recorded_digest = _read_disk_identity_file(
                        f"{journal_path}.disk-identity"
                    )
                    if recorded_state != "present" or recorded_digest != live_disk_identity:
                        raise AmbiguousMutationState(
                            "apfs_preparation_started has no completion checkpoint"
                        )

        if not journal.has_event(stage.event):
            journal.event(stage.event)
        if stage.event == "apfs_preparation_started":
            if not is_apfs_retry and live_disk_identity is not None:
                _write_journal_disk_identity(journal_path, live_disk_identity)
            _write_journal_boot_session(
                journal_path,
                require_durable=is_apfs_retry,
            )
            if is_apfs_retry:
                active_checker = (
                    has_active_apfs_resize_process
                    if has_active_resize is None
                    else has_active_resize
                )
                try:
                    is_active = bool(active_checker())
                except Exception:
                    is_active = True
                if is_active:
                    raise AmbiguousMutationState(
                        "apfs_preparation_started has no completion checkpoint"
                    )
        operation = getattr(adapter, stage.adapter_method, None)
        if operation is None or not callable(operation):
            raise Stage1Error(
                f"adapter does not implement {stage.adapter_method}"
            )
        with timing(stage.adapter_method):
            evidence = operation(plan)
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


def validate_stage1_resume(
    plan,
    journal,
    *,
    live_inventory=None,
    allow_unchanged_apfs_retry=False,
    has_active_resize=None,
    has_rebooted=None,
):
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
            if (
                stage.event == "apfs_preparation_started"
                and allow_unchanged_apfs_retry
                and _can_retry_unchanged_apfs_preparation(
                    plan,
                    journal,
                    live_inventory=live_inventory,
                    has_active_resize=has_active_resize,
                    has_rebooted=has_rebooted,
                )
            ):
                continue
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
