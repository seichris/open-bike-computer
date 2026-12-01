# v0.3.6 build 110 candidate

## Contents

v0.3.6 includes the Watch auto-pause changes from #849 and #850 and the
low-accuracy fallback first tested in `9899e8a0`. When the Watch has usable
speed but poor position accuracy, the fallback waits for ten seconds of stopped
speed with stationary bike motion readings. It also checks both signals before
resuming. The staged build 109 remains a separate, unpublished candidate.

Build 110 targets `WAVESHARE_AMOLED_175_PRODUCTION` and
`WAVESHARE_AMOLED_206_PRODUCTION`. The protected GitHub workflow builds and
signs both images from the exact release commit.

## Hardware evidence and release decision

On December 1, 2026 the maintainer requested release of the new auto-pause
candidate before the next ride, with the ride to follow. The following per-board
checks remain open for the signed build 110 images.

| Target | Production hardware evidence |
| --- | --- |
| 1.75-inch AMOLED | The USB uploader verified the local `9899e8a0` image on My bike 2. Boot identity, auto-pause, and auto-resume on the signed build 110 are pending. |
| 2.06-inch AMOLED | Boot identity and ride behavior on the signed build 110 are pending. |

The December 1 Watch trace replay used simulated bike motion input. Its absence
of pauses while Watch speed reported movement demonstrates the firmware veto
for those readings. The replay did not independently measure rolling or exercise
auto-resume.

The next ride tests quiet and normal stops in weak GPS, slow rolling and coasting
with an independent movement record, smooth departures after auto-pause, and
manual override. A false pause or a missed automatic resume remains possible
when weak Watch speed and the bike motion sensor disagree with actual movement.
