# Yoto delivery v0.1 issue index

Status: Approved. GitHub Issues owns task acceptance criteria and execution status; this file is only an ordered link index, not a second checklist.

Design: [capability map](../SPEC.md), [yoto-connection](../SPEC-yoto-connection.md), and [yoto-delivery](../SPEC-yoto-delivery.md). Approach and review checkpoints: [implementation plan](plan.md). Task 1 includes the corrected module spec snapshots for agents until these local documents are committed.

1. [#165: Review the provider contract](https://github.com/benregn/sound-shelf/issues/165) - `ready-for-agent`; no dependency.
2. [#166: Configure encrypted credentials](https://github.com/benregn/sound-shelf/issues/166) - blocked by #165.
3. [#167: Persist one connection](https://github.com/benregn/sound-shelf/issues/167) - blocked by #166.
4. [#168: Connect through Yoto's login page and settings](https://github.com/benregn/sound-shelf/issues/168) - blocked by #167.
5. [#169: Rotate credentials safely](https://github.com/benregn/sound-shelf/issues/169) - blocked by #168.
6. [#170: Accept one guarded delivery per book](https://github.com/benregn/sound-shelf/issues/170) - blocked by #169.
7. [#171: Reject ineligible books](https://github.com/benregn/sound-shelf/issues/171) - blocked by #170.
8. [#172: Run the bounded audio delivery path](https://github.com/benregn/sound-shelf/issues/172) - blocked by #171.
9. [#173: Send a short book and show its playlist](https://github.com/benregn/sound-shelf/issues/173) - blocked by #172.
10. [#174: Handle delivery failures and safe retry without progress](https://github.com/benregn/sound-shelf/issues/174) - blocked by #173.
11. [#175: Include the saved cover](https://github.com/benregn/sound-shelf/issues/175) - blocked by #174.
12. [#176: Document operation and exceptional recovery](https://github.com/benregn/sound-shelf/issues/176) - blocked by #175.
13. [#177: Verify one approved real delivery](https://github.com/benregn/sound-shelf/issues/177) - blocked by #176 and explicit permission for real provider/account operations.

Dependencies are also recorded natively in GitHub. Only Task 1 is initially labeled `ready-for-agent`. The connection slice includes settings in Task 4; the first delivery slice includes Send/results in Task 9. Keep review checkpoints in the plan; do not duplicate task checklists locally.
