# Yoto delivery v0.1 issue index

Status: Approved. GitHub Issues owns task acceptance criteria and execution status; this file is only an ordered link index, not a second checklist.

Design: [capability map](../SPEC.md), [yoto-connection](../SPEC-yoto-connection.md), and [yoto-delivery](../SPEC-yoto-delivery.md). Approach and review checkpoints: [implementation plan](plan.md).

1. [#165: Review the provider contract](https://github.com/benregn/sound-shelf/issues/165) - `ready-for-agent`; no dependency.
2. [#166: Configure encrypted credentials](https://github.com/benregn/sound-shelf/issues/166) - blocked by #165.
3. [#167: Persist one connection](https://github.com/benregn/sound-shelf/issues/167) - blocked by #166.
4. [#168: Connect through Yoto's login page and settings](https://github.com/benregn/sound-shelf/issues/168) - blocked by #167.
5. [#169: Keep the connection working with token refresh](https://github.com/benregn/sound-shelf/issues/169) - blocked by #168.
6. [#170: Accept one send per eligible book](https://github.com/benregn/sound-shelf/issues/170) - blocked by #169; absorbed the closed #171.
7. [#172: Create the playlist in Yoto](https://github.com/benregn/sound-shelf/issues/172) - blocked by #170.
8. [#173: Send a short book and show its playlist](https://github.com/benregn/sound-shelf/issues/173) - blocked by #172.
9. [#174: Handle delivery failures and safe retry without progress](https://github.com/benregn/sound-shelf/issues/174) - blocked by #173.
10. [#175: Include the saved cover](https://github.com/benregn/sound-shelf/issues/175) - blocked by #174.
11. [#176: Document operation and exceptional recovery](https://github.com/benregn/sound-shelf/issues/176) - blocked by #175.
12. [#177: Verify one approved real delivery](https://github.com/benregn/sound-shelf/issues/177) - blocked by #176 and explicit permission for real provider/account operations.

Dependencies are also recorded natively in GitHub. Only Task 1 is initially labeled `ready-for-agent`. The connection slice includes settings in Task 4; the first delivery slice includes Send/results in Task 8. Keep review checkpoints in the plan; do not duplicate task checklists locally.
