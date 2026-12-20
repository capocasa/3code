## Shrink `VerifyTimeoutMs` so the "silent-after-accept" verifyProfile
## regression returns in ~3s instead of the production 30s. The production
## value (an intdefine) is overridden here only for this test binary.
switch("define", "VerifyTimeoutMs=3000")
# Shrink the non-streaming black-hole ceiling so the "black-holed request
# dies at the cap" test runs in ~5s instead of the production 30min. The
# production value (an intdefine) is overridden here only for this test
# binary; the suite's other slow-wait tests stay well under it.
switch("define", "NonStreamTooLongMs=5000")
# Scaled streaming silence for the premature-cancellation reproduction
# (production QuietTooLongMs is 45s). Must stay above the slow-head
# test's 1400ms delay, and distinct from NonStreamTooLongMs so
# "network quiet for 3s" (StallClock) and "network quiet for 5s"
# (non-streaming cap) name different watchdogs. NetJoinBudgetMs is left
# at its formula (ConnectTimeoutMs + this + 5s = 38s) so StallClock
# publishes before the activity check can retire the worker.
switch("define", "QuietTooLongMs=3000")
