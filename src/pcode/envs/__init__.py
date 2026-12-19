"""Remote environments: machines a session host runs on instead of this one.

A named environment (`pcode env add NAME KIND ...`) is an instance of an
`EnvironmentProvider` (`pcode.envs.base`) of some kind: `ssh` for a machine you
can already reach, `gce` for a Compute Engine VM pcode creates, starts, stops
and snapshots, `local` for a directory on this machine (testing the path end to
end). Third-party kinds register through the `pcode.env_providers` entry-point
group (`pcode.envs.registry`).

A provider only knows its machine's lifecycle and how to run a command there
(`command`). Everything built on that is shared and provider-agnostic
(`pcode.envs.bootstrap`): installing the same pcode the terminal runs, pushing
the workspace and the model logins (`pcode.envs.auth`), starting the host,
bridging its socket over the provider's transport, and stopping an idle
machine. The terminal attaches through that bridge and reads the host's
journal from the copy the host sends (`pcode.host_mirror`).

Which model a session uses is independent of where it runs: any model
provider pcode supports works in any environment, given its login there.
"""
