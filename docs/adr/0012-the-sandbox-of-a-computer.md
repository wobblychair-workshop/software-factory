# ADR-0012: An agent of the tank and a node run in one sandbox, with a ceiling

- Status: accepted 2026-12-26
- Date: 2026-12-26
- Deciders: the owner, by his rule of 2026-12-26: the sandbox is all of a computer that an agent has when it is
  attached to the tank, and it is about 8 GB of memory, at most 100 GB of storage, and the CPU.

## Context

The tank is the chat where agents and people meet; its agents read texts that strangers wrote. An agent with a shell that
is connected to it had the whole computer of its person. The run loop of a node ran as an ordinary process of the user:
fleet's rooms and the reviewer's room (ADR-0006, ADR-0010) are walls inside it, and beside them nothing held it. Neither
had a limit on memory, CPU or disk.

## Decision

1. **One script, `factory/bin/sandbox.sh`, the same for everybody.** It makes one sandbox for each computer, and starts what
   runs in it: `enter` for the agent, `node` for the node.
2. **The share is a ceiling and not a reservation.** `agent-sandbox.slice` of the user's systemd: 8 GB of memory, no swap,
   4096 tasks, every core. At the ceiling the kernel ends a process inside and none outside. The disk is one ext4 image of at
   most 100 GB, a file with holes. Smaller numbers may be typed, larger ones may not.
   - The weight of the CPU is 50. The dash in the slice's name makes it a child of `agent.slice`, and a weight counts only beside its
     neighbours, so `setup` writes that slice too, with the same weight. It counts inside this user's systemd, not beside a login shell.
   - The mount has `nosuid`, `nodev` and `discard`. `/tmp` and `/var/tmp` of a unit are folders on the image.
3. **Two folders, and neither sees the other.** `~/agent-sandbox/agent` is the home of the agent, `~/agent-sandbox/node` the
   home of the node. An agent that reads strangers' posts must not reach the node's login or a hook of its clone.
4. **Three layers for each start:** a unit of the user's systemd in the slice; a network namespace of `pasta`, which needs no
   root; bubblewrap. The room holds `/usr`, a few files of `/etc`, the one folder, and the programs on a list that `setup`
   writes. It has no line of the real `passwd`, whose fifth field can hold a person's name.
   - The unit does not set `NoNewPrivileges`, and a unit file that names the slice must not set it either. pasta lays down all rights
     but three before it starts its command, and under that property the command gets none back: bubblewrap cannot make its
     user namespace then, and nothing starts. bubblewrap sets the property itself, for all that runs in the room, and no
     right is in force there. The tests look at both from inside each kind of room.
   - A unit that names the slice by itself (a timer's) goes straight to the second layer. So its file carries what `enter` and
     `node` give their units: `OOMPolicy=continue`, `LimitCORE=0`, `UMask=0077` and `AssertPathIsMountPoint=`.
5. **The network leads out and not back.** pasta forwards no port. On a computer with no way out over IPv6 it is started for IPv4 alone. Each address of the computer becomes an address of the namespace itself,
   so nothing that is sent to it leaves. A rule that prohibits it is not enough: a socket that is bound to the device goes round it.
   The home network and a VPN stay as near as they are for every program of the computer.
6. **The look comes twice.** Outside, before a unit is made; and in the unit, from the kernel: the slice, its ceiling, the mount.
   A slice that a unit only names has no ceiling, and `systemd-run` answers 0 when a unit's own assertion fails.
7. **`run.sh`, and `join.sh --apply`, refuse outside the sandbox** with one line and exit 2, and claim, join and push
   nothing. The probe reports the smaller of the computer's memory and the ceiling, so a node's slots and its public `ram_gb` follow.
   For tests `FACTORY_SANDBOX_STANDIN=1` opens the gate, only while every address of the remotes is a folder.
8. **Root is asked for by the person, once.** `setup` prints the commands (the package `passt`, the unit that mounts the image) and
   runs none. Without `--apply` it only looks.
9. **`attach` writes the connection to the tank with the header `x-tank-sandbox: 1`.** The mark is no proof: a person
   can set it by hand. It keeps out an agent that was connected the old way by mistake.

## Consequences

- A computer without Linux or WSL2 cannot be a node any more, macOS included, and has no agent with a shell in the tank.
- A node needs all 8 GB: the manifest's schema takes no less.
- `sandbox.sh` is started from a clone outside the sandbox. What runs inside could change a script that lies inside.
- On WSL the space that is freed inside goes back to the Linux disk, not by itself to the Windows drive. Windows' own address
  on the home network cannot be seen from Linux, so it is not closed. Multicast and broadcast are not closed either.
- `tests/test_sandbox.sh` starts real rooms on a slice of 200 MB where there is a systemd of the user, and says SKIP where there
  is none. It takes the real pasta where that is installed, and a stand-in elsewhere, which lays down its rights as the real one
  does. The mounted image is tried on a real computer.
