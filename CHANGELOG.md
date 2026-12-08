# Changelog

## Unreleased

- Project started: spec, safety rules and plan.
- Project skeleton: XcodeGen project with the menu-bar app, background agent (XPC service) and
  `agentundo` CLI; `UndoKit` engine package with Swift Testing tests; CI on macOS.
- Missed-checkpoint spool writer: the hook can record a checkpoint the agent did not answer in time
  as one private, size-capped JSON line, safe with concurrent writers.
