# Known limitations

- Diagnostics describe the last saved version of a file, because the
  compiler reads from disk.
- References, rename and call/type hierarchy stay within the project that
  the request starts from.
- Macro code other than plain `{% if %}` branches (`{{ }}`,
  `{% for %}`, `macro` bodies) is not analyzed. Inlay hints don't cover
  parameters.
- The server runs on one thread. Long requests yield to others, but requests
  run one at a time.
- Windows is untested: it may work, but nobody has tried it yet ([#16](https://github.com/TunkShif/clear-ls/issues/16)).

See [docs/dev/architecture.md](dev/architecture.md#known-limitations) for the
full list.

