# Docker's default seccomp profile, as an OCI profile for x86-64, with the rules a
# rootless-in-userns buildah needs: namespaces and mounts (gated on CAP_SYS_ADMIN
# in Docker's) and chroot.
import json, sys
src = json.load(open(sys.argv[1]))
amd = {"amd64", "x86", "x32"}
build = ["unshare", "clone", "clone3", "setns", "mount", "umount", "umount2", "pivot_root",
         "fsopen", "fsconfig", "fsmount", "fspick", "move_mount", "open_tree", "mount_setattr", "chroot"]
rules = []
for r in src["syscalls"]:
    inc, exc = r.get("includes") or {}, r.get("excludes") or {}
    if inc.get("caps") or exc:            # capability-gated, or the arg-filtered clone/clone3
        continue
    if inc.get("arches") and not amd & set(inc["arches"]):
        continue
    names = [n for n in r["names"] if n not in build]
    if names:
        rule = {"names": names, "action": r["action"]}
        for k in ("args", "errnoRet"):
            if r.get(k): rule[k] = r[k]
        rules.append(rule)
rules.append({"names": build, "action": "SCMP_ACT_ALLOW"})
json.dump({"defaultAction": src["defaultAction"], "defaultErrnoRet": src.get("defaultErrnoRet", 1),
           "architectures": ["SCMP_ARCH_X86_64", "SCMP_ARCH_X86", "SCMP_ARCH_X32"],
           "syscalls": rules}, open(sys.argv[2], "w"), indent=1)
