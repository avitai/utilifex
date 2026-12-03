"""Run a job on a machine several independent processes share.

`utilifex-job run` starts heavy work; `utilifex-job measure` gives one job the machine to
itself for a timing. The memory a job declares is its request everywhere and a hard limit where
the kernel enforces one (Linux, through a systemd user scope); elsewhere the tool says so.
"""
