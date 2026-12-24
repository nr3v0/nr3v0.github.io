---
title: "Multi-arch container builds on RHEL 10: the step the docs leave out"
date: 2026-12-14 00:30:00 -0700
tags: ["RHEL", "podman", "containers", "SELinux", "homelab"]
---

I wanted one image for both my amd64 servers and my arm64 boxes, built on an
amd64 RHEL 10 host. Red Hat's guide makes it look like one command:

```sh
podman build --platform linux/arm64,linux/amd64 \
  --manifest quay.example.com/me/multi-arch-test .
podman manifest push --all quay.example.com/me/multi-arch-test
```

The guide is [Build multi-architecture images](https://docs.redhat.com/en/documentation/red_hat_enterprise_linux/10/deploy-build_multi_architecture_images)
in the RHEL 10 documentation. Its only prerequisite is the `container-tools`
package. What it leaves out is that
on an amd64 host the arm64 half cannot run a single `RUN` step until the kernel
has an arm64 emulator registered. RHEL 10 does not ship one, and the obvious
way of adding one collides with SELinux. This post is what it took to get
there, including the mistake that locked up the whole host.

## Why it needs an emulator

The amd64 half builds natively. In the arm64 half every `RUN` step starts
arm64 programs (`/bin/sh`, `microdnf`, ...). An amd64 kernel can only do that
if `binfmt_misc` has a handler that hands arm64 ELF files to QEMU user-mode
emulation, `qemu-aarch64-static`. Steps that only copy files, like `FROM` and
`COPY`, work without one, so the build gets as far as the first `RUN`.

## Failure 1: `Exec format error`

```text
exec container process `/bin/sh`: Exec format error
```

No handler is registered. RHEL 10's repositories and EPEL have `qemu-kvm`, but
no `qemu-user-static`. Search for this error and most answers, human or AI,
say to register the emulators from a helper container:

```sh
sudo podman run --rm --privileged docker.io/multiarch/qemu-user-static --reset -p yes
```

Don't. On RHEL it leads straight to the next failure.

## Failure 2: segmentation fault, and SELinux

With the helper's registration in place, every arm64 program in a build or
`podman run --platform linux/arm64` died:

```text
container exited on segmentation fault
```

Exit code 139. The audit log had the real cause:

```text
avc: denied { read } for comm="sh" path="/usr/bin/qemu-aarch64-static"
scontext=...container_t:s0:c14,c518
tcontext=...container_file_t:s0:c1022,c1023
```

The helper registers an interpreter that lives in the helper container's own
filesystem, labelled `container_file_t` with that container's MCS categories.
The build container runs with different categories, so SELinux refuses it the
read. This is an MCS mismatch, so an `audit2allow` module does not help. It
works with `--security-opt label=disable`, which is exactly the confinement I
want to keep.

To watch for denials while you build:

```sh
sudo ausearch -m avc -ts recent -i
```

Run that before you reach for `setenforce 0`. Permissive mode makes the
segfault go away, but it does so by switching off the protection for every
container on the host, and it hides which file was the problem.

## The fix: a host-side emulator, registered with the `F` flag

Put the static emulator on the host, where it gets an ordinary `bin_t` label,
and register it with the `F` (fix binary) flag. With `F` the kernel opens the
emulator once, at registration, and uses that open file for every arm64
program afterwards, in any container. No container ever has to read the file,
so the SELinux question never comes up.

There are two ways to get the emulator onto the host.

### Option 1: the copr package

[viniciusferrao/qemu-user-static](https://copr.fedorainfracloud.org/coprs/viniciusferrao/qemu-user-static/)
on Fedora copr builds the user-static packages from Fedora's qemu 10.2.0
source for EL9 and EL10. It says itself that Red Hat ships `qemu-user-static`
in neither RHEL nor EPEL. Its repositories are for x86_64 and ppc64le
*hosts*, and its description is about running x86_64 programs on ppc64le. That
reads as if it does not help here, but the x86_64 repository carries an
emulator for each target architecture, arm64 included:

```sh
sudo dnf copr enable viniciusferrao/qemu-user-static
sudo dnf install qemu-user-static-aarch64
```

I unpacked that package without installing it. It contains
`/usr/bin/qemu-aarch64-static`, an x86-64 static binary, and
`/usr/lib/binfmt.d/qemu-aarch64-static.conf` with the same magic and mask as
the rule below and the `F` flag. Its install script restarts
`systemd-binfmt`, which registers the rule at once and again at every boot. So
this route also survives a reboot, and nobody types the rule by hand.

It is a community build, not something Red Hat supports. I worked out the
manual route below before I knew about it and have not run the package on my
host. If you install it after registering by hand, remove the manual entry
first (see the end of the gotcha below), because both use the name
`qemu-aarch64`.

### Option 2: copy the emulator out of the image

```sh
# 1. Copy the static emulator onto the host
sudo podman create --name qtmp docker.io/multiarch/qemu-user-static
sudo podman cp qtmp:/usr/bin/qemu-aarch64-static /usr/local/bin/
sudo podman rm qtmp
sudo chmod 755 /usr/local/bin/qemu-aarch64-static
sudo restorecon -v /usr/local/bin/qemu-aarch64-static    # label: bin_t

# 2. Register it with the F flag
sudo tee /proc/sys/fs/binfmt_misc/register >/dev/null <<'EOF'
:qemu-aarch64:M::\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\xb7\x00:\xff\xff\xff\xff\xff\xff\xff\x00\xff\xff\xff\xff\xff\xff\xff\xff\xfe\xff\xff\xff:/usr/local/bin/qemu-aarch64-static:F
EOF
```

The file in `/usr/local/bin` stays across reboots. The registration does not:
repeat step 2 after every boot, or let `systemd-binfmt` do it from a file in
`/etc/binfmt.d/` (read the gotcha first).

## Gotcha: a bad rule stops every program on the host

The `\x00` escapes in that rule have to reach the kernel as text, and the
kernel decodes them itself. Mine went through `echo` in zsh, whose builtin
`echo` turns `\x00` into real zero bytes. `printf` with the rule as its format,
`echo -e` and `$'...'` do the same. The kernel then took a magic and mask cut
short at the first zero byte:

```text
magic 7f454c46020101
```

That shortened rule matches every 64-bit ELF file: every amd64 program on the
host, and the emulator itself. Each program start went to the emulator, and the
emulator start went to the emulator, until the kernel gave up:

```text
zsh: too many levels of symbolic links: awk
```

No symlink is involved; that is just how `ELOOP` reads. From that moment no new
program could start: no `sudo`, no `systemctl`, no ssh login. Only shell
builtins work. If a root shell is still open, its builtin `echo` can remove the
rule:

```sh
echo -1 > /proc/sys/fs/binfmt_misc/qemu-aarch64
```

Otherwise the host has to be restarted. Mine was.

Write the rule only with the quoted heredoc above, or with
`printf '%s\n' '<rule>'`, and check it at once, in the same root shell:

```sh
grep -E '^(magic|mask)' /proc/sys/fs/binfmt_misc/qemu-aarch64
# magic 7f454c460201010000000000000000000200b700
# mask ffffffffffffff00fffffffffffffffffeffffff
```

If the magic is shorter than that, remove the rule with the builtin `echo -1`
above before you do anything else.

The same goes double for `/etc/binfmt.d/`: a cut-off rule there stops every
program early in the next boot, with no shell to repair it from. Write the file
with a quoted heredoc, compare it with the line above, and test it with
`systemctl restart systemd-binfmt` and the check above before you trust it at
boot. The copr package avoids the problem by shipping the file.

## Verify and build

```sh
cat /proc/sys/fs/binfmt_misc/qemu-aarch64
# enabled
# interpreter /usr/local/bin/qemu-aarch64-static
# flags: F

podman run --rm --platform linux/arm64 registry.access.redhat.com/ubi10/ubi-micro uname -m
# aarch64

podman build --platform linux/arm64,linux/amd64 --manifest quay.example.com/me/multi-arch-test .
podman manifest push --all quay.example.com/me/multi-arch-test
```

This works rootless and as root, with SELinux enforcing and containers
confined. I have built and pushed my first two-architecture images this way.

## Things to know

- **arm64 build containers see fewer packages.** On a subscribed RHEL host a
  build container gets the RHEL repositories through the host's subscription,
  and mine covers x86_64 only. The arm64 half sees the UBI repositories and
  nothing else, so packages that are in RHEL but not in UBI (`sshpass`, for
  one) are missing there.
- **Emulation is slow, and some tools crash under it.** Put compile steps
  whose output does not depend on the architecture in a
  `FROM --platform=$BUILDPLATFORM` stage, so they run natively, and keep only
  package installs in the per-architecture stage.
- **None of this is supported by Red Hat.** RHEL ships no user-mode
  emulator, so both routes above rely on community builds. That is fine for
  a homelab or for test builds, not for images you have to stand behind.
- **For more than a homelab,** build each architecture natively. The
  supported way on RHEL itself is `podman farm build`: point it at a farm of
  machines of different architectures, each running a Podman socket, and it
  builds the image on every one and joins the results in one manifest list.
  The [RHEL 10.0 release notes](https://docs.redhat.com/en/documentation/red_hat_enterprise_linux/10/whats_new-rhel_10_0_new_features_and_enhancements_containers)
  list it as fully supported and faster than `podman build --platform`.
  Beyond Podman, arm64 nodes in a multi-arch OpenShift cluster or a
  Tekton or Konflux pipeline with a builder per architecture do the same,
  joined with `podman manifest`. All of these avoid emulation.
