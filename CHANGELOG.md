Changelog

0.9.4  Kimi K3.2 Flash, curated model rows, wizard sorting,
       sandwall 0.5.41

- **Kimi K3.2 Flash known-good on Kimi Code:** `k3.2-flash`, always
  thinking, `off` never offered, vision mark off until probed.
- **Kimi K3.2 Flash on OpenRouter:** `moonshotai/kimi-k3.2-flash` is
  curated there too, same always-thinking `low`/`high`/`max` effort,
  temperature omitted.
- **Sailresearch and OpenRouter rows curated:** retired rows dropped,
  sailresearch kimi rows lose the `off` rung, current OpenRouter line in
  including `deepseek-v4.1-flash-1214`.
- **Wizard model lists sort by family**, reversed within a family.
- **Splice tokens** (`@.` `@!` `@$` `@>`) answer across `:clear` and
  resume, a valueless token splices nothing, tokens may follow
  punctuation.
- **Long diffs fold between whole hunks (#78).**
- **Prompts stop the DeepSeek harness spelunking** and drop retired
  skill references.
- **Leaner session context:** the preamble carries git state only (no
  `cwd:` line, no top-level file listing), and bash drops a redundant
  leading `cd <session dir> &&` from model commands.
- **sandwall pinned to 0.5.41** (landlock self roots for `nim devel`).

