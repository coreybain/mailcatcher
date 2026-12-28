# Let a paired reader update a workstation through a root helper

People want to update every workstation from one Mac, but the listener accepts mail from any local program and must not run as root. Give it no privileges. It asks through a file, and a separate root job decides.

The request holds only a random ID. The job treats it as hostile. It opens the file without following links, checks owner, mode, size and age on the open file, and removes it. Then it runs the installed binary's own signed update, which accepts only a newer release from the built-in repository and key. The job writes its status in a root-owned directory, never in the listener's.

An administrator turns this on per workstation, on that workstation. The relay cannot turn it on. A stolen reader token can therefore update a managed listener to the current signed release, run diagnostics or shorten retention to an hour. It cannot choose what gets installed, downgrade anything or run a command.

We rejected SSH from the Mac because it needs a login on every machine. We rejected commands or URLs sent through the relay because the relay would then control every workstation. Scheduled updates remain available without management.
