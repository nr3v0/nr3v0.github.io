---
title: "A JetKVM DC power module on a NanoKVM's serial port"
date: 2026-12-21 21:00:00 -0700
tags: ["NanoKVM", "JetKVM", "homelab", "serial", "power"]
---

My lab machines are mini PCs with 19 V barrel-jack supplies, each with a
NanoKVM in front of it. The NanoKVM gives me the screen, the keyboard and a
press of the power button. What it cannot do is cut the power when a machine
hangs so hard that the button does nothing.

JetKVM sells a small DC power module for that. It sits in the DC cable
between the supply and the computer, switches the output, and measures volts,
amps and watts. It is made for a JetKVM, and it talks to one over an RJ12
cable. That cable carries a plain 3.3 V serial line, and the NanoKVM has a
spare 3.3 V serial port. So I wired the two together. It works: three wires,
no level shifter, and no change to the NanoKVM's own software.

This post covers the wiring, the protocol, the order I tested it in, what I
measured on a real mini PC, and the things that went wrong along the way.

## Can the module power the NanoKVM too?

That was my first question. The module puts 5 V on pin 6 of its RJ12 socket,
because that is how it powers a JetKVM. My NanoKVMs run on PoE, though, and
joining that 5 V to the NanoKVM's own 5 V would tie two supplies together. So
pin 6 stays open. Powering a NanoKVM from pin 6 *instead of* PoE may well
work, but I did not find the pin's current limit, so I have not tried it.

## The wiring

The NanoKVM's UART0 is its system console. UART1 (`/dev/ttyS1`) and UART2 are
free, and their pins are 3.3 V. The module's controller is an RP2040, also
3.3 V.

| NanoKVM, UART1 | | DC module, RJ12 (JetKVM's pin numbers) |
|---|---|---|
| GND | to | pin 1, GND |
| RX | from | pin 2, the module's transmit |
| TX | to | pin 3, the module's receive |
| nothing | | pins 4 (3V3), 5 (not connected), 6 (5 V out): leave open |

Meter the cable before you trust that table. JetKVM documents the pinout of
the JetKVM's socket, not of the module's, and a six-wire RJ12 cable can be
straight or reversed. With a reversed cable, GND and the 5 V line swap
places. On mine, with the module on its supply and nothing else connected,
pin 1 read 0 V, pin 2 3.3 V, pin 3 0 V and pin 6 4.8 V. That matches JetKVM's
numbering, and the serial line is at a safe level for the NanoKVM. The
NanoKVM's header order is only shown in a photo, so go by the board's print
and the meter there too.

## The protocol

I read it in JetKVM's firmware source (`jetkvm/dc-extension-firmware`,
version 0.2.0), and the module behaved exactly as the source says.

- 115200 baud, 8N1, no flow control.
- About once a second, unasked, the module sends one line:

  ```text
  <on>;<mV>;<mA>;<mW>;<restore>
  1;19012.00;842.00;16010.00;2
  ```

  `on` is 0 or 1. `restore` says what the output does when the module gets
  power back: 0 stays off, 1 switches on, 2 returns to its last state.
- The commands are `PWR_ON`, `PWR_OFF`, `RESTORE_MODE_OFF`,
  `RESTORE_MODE_ON`, `RESTORE_MODE_LAST_STATE` and `VERSION`.

Quirks that a script has to handle:

- **No command is ever acknowledged.** You find out it worked from the next
  status line or two.
- **A command must end in a bare `\n`.** The firmware compares whole lines,
  so `PWR_ON\r\n` is ignored without a word. The NanoKVM's web serial
  terminal sends `\r` for Enter. You can watch the status lines there, but
  typing a command does nothing.
- **Send an empty line first**, as the JetKVM does, to clear any half-received
  input.
- **Turn terminal echo off.** With echo on, the NanoKVM sends the module's own
  status lines back to it, and they can run into a command.
- **The first line after the module powers up can start with a stray byte.**
  Skip any line that does not match the pattern, and take the next.
- **With nothing attached, the readings are not zero.** The current can even
  be slightly negative (`0;248.00;-1.95;0.00;0`). With the output on, the
  module reads about 58 mA, 1.1 W at 19 V on its own. Take the on/off state
  from the first field, not from the voltage.

## Testing it in order

I went one step at a time, each step only adding risk once the step before
had passed. The NanoKVM has no `timeout` command, so I defined a small
listener first:

```sh
listen() { cat /dev/ttyS1 & p=$!; sleep "$1"; kill $p; }
stty -F /dev/ttyS1 115200 cs8 -cstopb -parenb -crtscts clocal raw -echo
```

1. **Loopback on the NanoKVM alone.** One jumper between TX and RX:
   `listen 3 & sleep 1; echo hello > /dev/ttyS1; wait`. 20 lines out of 20
   came back intact. That proves the header, the port and the speed.
2. **Meter the module**, as above.
3. **Listen only.** GND and the module's transmit to the NanoKVM's RX, its
   TX still unconnected. `listen 4` gave clean status lines with five
   fields. The module transmits without anything on its 3V3 pin.
4. **Ask for the version**, which switches nothing. With TX connected:
   `printf '\nVERSION\n' > /dev/ttyS1` was answered with
   `EXTVER;jetkvm-dc;0.2.0`, between the status lines.
5. **Set the restore mode and switch the empty output.**
   `RESTORE_MODE_LAST_STATE` changed the last field from 0 to 2. `PWR_ON`
   gave 19.04 V on DC OUT, and `PWR_OFF` took it away. Each change showed up
   within about two status lines. A new module starts in restore mode 0, so
   after a power cut it would leave the computer off. Set it before a machine
   depends on it.
6. **Pull the module's own supply.** With the output on and restore mode 2,
   I unplugged DC IN for about 40 seconds. The first line after power
   came back already said `on=1` at 19.04 V, without any command. The
   NanoKVM, on PoE, did not notice.
7. **Only then a real computer.**

## On a real mini PC

The test machine is a mini PC with a 19 V, 5 A supply. The module reports
once a second, so short peaks fall between readings.

| State | Draw |
|---|---|
| Module alone, output on | about 1.1 W |
| PC off, with power on the jack | 2.3 to 2.4 W |
| Booting | about 41 W (40 to 47 W) |
| Idle desktop (Fedora 45 live) | about 15 W |
| All cores busy for 60 s (`sha256sum /dev/zero` on each) | 76.8 W average, 78.7 W and 4.21 A at the highest reading |
| The same, plus a 4K video playing (25 readings in 25 s) | 78.0 W and 4.17 A average, swinging between 69 and 88 W; 87.9 W and 4.71 A at the highest reading |

The module and the supply are both rated 5 A at most. On CPU load alone the
highest reading left about 16% headroom. With the video on top it was about
6%, and one reading a second can miss higher peaks. So this PC runs close to
the module's limit, and I would not leave it on sustained full load through
this module and supply, or I would cap its CPU power in the BIOS. The module
takes 9 to 20 V. A supply above that, or above 5 A, must not go through it.

`PWR_OFF` took the PC from 41 W to nothing in under a second: the picture
and the USB devices were gone. That is the same as pulling the plug, and the
right tool only for a machine that no longer answers.

## What went wrong on the way

- **Power alone did not start the PC.** After the first `PWR_ON` it stayed in
  standby at 2.4 W until I pressed its power button. Its BIOS was set to stay
  off after a power loss. With "always on" in the BIOS, `PWR_ON` was enough:
  it started by itself five seconds after power came back, with a picture
  13 seconds and USB 21 seconds after `PWR_ON`. Check this setting before you
  count on the module to bring a machine back.
- **The NanoKVM's `/data` was read-only with 6.9 GB free.** I first thought
  the card was full and wanted to resize the partitions. The real cause was
  Virtual Disk: it was on, so the NanoKVM served the data partition to the
  PC as a USB disk and mounted it read-only for itself. Detaching that disk
  and mounting `/data` again made it writable. Turning Virtual Disk off in
  the web page before an upload should do the same; I have not tried it.
- **The 2.9 GB Fedora ISO did not boot as a CD-ROM.** The BIOS showed no boot
  entry for it. Its UEFI boot image sits past the 2.2 GB point where Linux's
  USB mass-storage gadget has cut CD-ROM images off, which is the likely
  reason, but I have not proven that this NanoKVM's kernel has the limit.
  Presented as a read-only USB disk instead, the same hybrid ISO booted.
- **Copying the ISO to the NanoKVM was slow.** ssh and rsync reached about
  1.5 MB/s, limited by the NanoKVM's CPU. A plain TCP stream into `nc -l`
  managed about 4 MB/s, 2.9 GB in 12 minutes. Check the checksum on the card
  afterwards.

## Buttons in the NanoKVM web page

I wanted to switch the module from the browser without changing the NanoKVM
app. The web page's Scripts menu runs shell scripts from the device, so the
answer turned out to be one helper and five two-line scripts around it:
`dc-status.sh`, `dc-on.sh`, `dc-off.sh`, `dc-force-off.sh` and
`dc-cycle.sh`.

The helper, `dcctl`, is about 200 lines of Python, run with the NanoKVM's own
`python3`. It takes a lock on the port, because two readers on one serial
port each get only part of the data. It sets the port raw at 115200 with
echo off, drops the half line it may have joined in the middle of, and
matches each status line in full:

```python
LINE = re.compile(rb"([01]);(-?\d+(?:\.\d+)?);(-?\d+(?:\.\d+)?);(-?\d+(?:\.\d+)?)(?:;([012]))?")
```

A command goes out with the empty line in front and a bare `\n` at the end:

```python
os.write(self.fd, b"\n" + command.encode() + b"\n")
```

Since nothing is acknowledged, every change is confirmed from the status
lines that follow, and sent a second time if the state has not changed
within about four seconds. `dcctl off` and `dcctl cycle` refuse while the
computer draws more than 6 W, the highest of two readings. With the module's
own 1.1 W counted, an off PC reads about 2.4 W and a running one 15 W or more,
so 6 W sits safely between them. To cut the power anyway, there is
`force-off`. On the real unit `off` refused at 69 W, as intended.

One more detail: the web page hides the output of a script that fails, so
each script prints `dcctl`'s errors and always exits 0. A missing wire then
shows up as "no status from the DC module: check that it has power, and the
GND, RX and TX wires" instead of an empty box.

## What I have not tested

- `dc-cycle` and `dc-force-off` on the real hardware. `off` (refusing), `on`
  and `status` were run there, and switching off and on by hand worked.
- A click on the scripts in the web page. I ran them over ssh.
- A heavier GPU load than one 4K video, or any long run. One NanoKVM, one
  module, one PC.
- Powering the NanoKVM from the module's pin 6.

Next, the Redfish service I run in front of the NanoKVMs could use the module
for a hard power off and for a power state taken from watts rather than from
the power LED. It does not do that yet.

## Sources

- JetKVM DC module firmware: <https://github.com/jetkvm/dc-extension-firmware>
- JetKVM's side of the protocol: <https://github.com/jetkvm/kvm> (`serial.go`)
- The RJ12 extension port pinout:
  <https://jetkvm.com/docs/peripheral-devices/extension-port>
- The module: <https://jetkvm.com/products/dc-power-control>
- NanoKVM UARTs: <https://wiki.sipeed.com/hardware/en/kvm/NanoKVM/user_guide.html>
