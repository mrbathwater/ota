#!/usr/bin/env python3
"""Gives the SUSFS in the kernel sources defaults of our own, so that they do not depend on a module on the device.

- When the first zygote is started (KernelSU watches for that anyway):
  - uname reports the release and version of the kernel of the stock OS, unless userspace has set a uname
    already. Not earlier, because until then the system itself reads the kernel version, e.g. to load modules.
    Not later, because the zygote remembers the kernel version for all apps (os.version), and an app can
    compare that to what uname tells it.
    A uname set later from userspace (ksu_susfs set_uname, e.g. by a module) still replaces the default.
  - Apps cannot find out through getpriority/setpriority which other apps are running (SUSFS' priority uid
    filter for all app uids). Otherwise the uid of every running app shows, also of apps whose packages are
    hidden from the asking app. ksu_susfs set_priority_uid_filter replaces the default with a list.
- Independent of the defaults, a correction of that filter: SUSFS also applies it to ioprio_get/ioprio_set, but
  there it forgets the exception for the asking app's own uid that getpriority/setpriority have. An app asking
  about itself by uid would be told it has no processes, which no stock kernel says. Apps can reach these
  syscalls (bionic's seccomp allowlist for apps has both).
- Once the storage of the device is unlocked for the first time after boot (SUSFS watches for that anyway):
  mounts flagged as suspicious are hidden from all processes without root (otherwise off until userspace asks).

Strict like the SUSFS patch itself: if the code this is inserted into has changed, fail instead of guessing.
"""
import argparse
import sys

ANCHOR_CALL = '\tSUSFS_LOGI("/sdcard is decrypted\\n");\n'
ANCHOR_FUNCTION = 'static void susfs_sdcard_cleanup_fn(struct work_struct *work)\n'
# KernelSU calls this when it sees the first zygote being executed (or its own userspace reporting post-fs-data)
BOOT_EVENT_FUNCTION = 'void on_post_fs_data(void)\n{\n'
BOOT_EVENT_ANCHOR = '    done = true;\n    pr_info("on_post_fs_data!\\n");\n'
# block/ioprio.c, once in ioprio_set and once in ioprio_get. kernel/sys.c has the same line inside
# 'else if (!uid_eq(uid, cred->uid))', here the check for the own uid is missing.
IOPRIO_FILTER = 'if (current_uid().val >= 10000 && susfs_is_priority_uid_filtered(uid.val))'
IOPRIO_FILTER_FIXED = ('if (current_uid().val >= 10000 && !uid_eq(uid, current_uid()) &&\n'
                       '\t\t\t\t    susfs_is_priority_uid_filtered(uid.val))')
REQUIRED = [
    'DEFINE_STATIC_KEY_FALSE(susfs_is_hide_sus_mnts_for_non_su_procs_enabled);',
    'static struct st_susfs_uname my_uname = {0};',
    'DEFINE_STATIC_KEY_FALSE(susfs_is_uname_spoof_buffer_set);',
    'bool is_susfs_uname_set = false;',
    'static DEFINE_SEQLOCK(susfs_uname_seqlock);',
    'static bool susfs_priority_uid_filter_all = false;',
    'static char *susfs_priority_app_strings = NULL;',
    'static DEFINE_MUTEX(susfs_mutex_lock_priority_uid_filter);',
]


def c_string(value):
    if any(ord(c) < 0x20 or ord(c) > 0x7e for c in value) or len(value) > 64:
        sys.exit(f'Not usable as a uname string: {value!r}')
    return '"' + value.replace('\\', '\\\\').replace('"', '\\"') + '"'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source', required=True, help='fs/susfs.c of the kernel')
    parser.add_argument('--boot-event', required=True, help='runtime/boot_event.c of KernelSU')
    parser.add_argument('--ioprio', required=True, help='block/ioprio.c of the kernel')
    parser.add_argument('--release', help='uname release of the stock kernel')
    parser.add_argument('--version', help='uname version of the stock kernel')
    args = parser.parse_args()
    if bool(args.release) != bool(args.version):
        sys.exit('--release and --version only work together')

    with open(args.source) as f:
        source = f.read()
    for needle in REQUIRED + [ANCHOR_CALL, ANCHOR_FUNCTION]:
        if source.count(needle) != 1:
            sys.exit(f'{args.source} has changed, expected exactly once: {needle.strip()}')
    if not all(source.index(needle) < source.index(ANCHOR_FUNCTION) for needle in REQUIRED):
        sys.exit(f'{args.source} has changed, the defaults would be applied before what they use is defined')

    uname = ''
    if args.release:
        uname = f'''
	write_seqlock(&susfs_uname_seqlock);
	if (!is_susfs_uname_set) {{
		strscpy(my_uname.release, {c_string(args.release)}, __NEW_UTS_LEN);
		strscpy(my_uname.version, {c_string(args.version)}, __NEW_UTS_LEN);
		is_susfs_uname_set = true;
		applied = true;
	}}
	write_sequnlock(&susfs_uname_seqlock);
	if (applied && !static_key_enabled(&susfs_is_uname_spoof_buffer_set))
		static_branch_enable(&susfs_is_uname_spoof_buffer_set);
	SUSFS_LOGI("build defaults: uname %s\\n", applied ? "set" : "left as set by userspace");
'''
    early = f'''/* Defaults of this build, see kernel-flavor/apply-defaults.py */
void susfs_apply_build_defaults_early(void)
{{
	bool applied = false;

	/* Stored as if userspace had asked for it, so that it survives the uids being resolved again */
	mutex_lock(&susfs_mutex_lock_priority_uid_filter);
	if (!susfs_priority_app_strings) {{
		susfs_priority_app_strings = kstrdup("all", GFP_KERNEL);
		if (susfs_priority_app_strings) {{
			WRITE_ONCE(susfs_priority_uid_filter_all, true);
			applied = true;
		}}
	}}
	mutex_unlock(&susfs_mutex_lock_priority_uid_filter);
	SUSFS_LOGI("build defaults: priority uid filter %s\\n", applied ? "for all app uids" : "left as set by userspace");
	applied = false;
{uname}}}

'''
    function = f'''{early}/* Default of this build, see kernel-flavor/apply-defaults.py */
static void susfs_apply_build_defaults(void)
{{
#ifdef CONFIG_KSU_SUSFS_SUS_MOUNT
	if (!static_key_enabled(&susfs_is_hide_sus_mnts_for_non_su_procs_enabled))
		static_branch_enable(&susfs_is_hide_sus_mnts_for_non_su_procs_enabled);
	SUSFS_LOGI("build defaults: hiding sus mounts for non su procs\\n");
#endif
}}

'''
    source = source.replace(ANCHOR_FUNCTION, function + ANCHOR_FUNCTION)
    source = source.replace(ANCHOR_CALL, ANCHOR_CALL + '\tsusfs_apply_build_defaults();\n')
    with open(args.source, 'w') as f:
        f.write(source)

    with open(args.boot_event) as f:
        boot_event = f.read()
    for needle in (BOOT_EVENT_ANCHOR, BOOT_EVENT_FUNCTION):
        if boot_event.count(needle) != 1:
            sys.exit(f'{args.boot_event} has changed, expected exactly once: {needle.strip()}')
    boot_event = boot_event.replace(BOOT_EVENT_FUNCTION, 'extern void susfs_apply_build_defaults_early(void);\n\n'
                                    + BOOT_EVENT_FUNCTION)
    boot_event = boot_event.replace(BOOT_EVENT_ANCHOR, BOOT_EVENT_ANCHOR + '    susfs_apply_build_defaults_early();\n')
    with open(args.boot_event, 'w') as f:
        f.write(boot_event)
    with open(args.ioprio) as f:
        ioprio = f.read()
    if ioprio.count(IOPRIO_FILTER) != 2 or 'uid_eq(uid, current_uid())' in ioprio:
        sys.exit(f'{args.ioprio} has changed, expected exactly twice and without a check for the own uid: '
                 + IOPRIO_FILTER)
    with open(args.ioprio, 'w') as f:
        f.write(ioprio.replace(IOPRIO_FILTER, IOPRIO_FILTER_FIXED))

    print('Applied build defaults to SUSFS' + (f': uname {args.release} {args.version}' if args.release else ''))


if __name__ == '__main__':
    main()
