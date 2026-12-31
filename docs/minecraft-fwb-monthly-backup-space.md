# FWB monthly backup space

Can the backup claim hold one FWB world archive per month for 12 months,
beside the nightly copies? Numbers are from 2026-12-31, after that night's
backup: the job's own metrics and log. The claim itself was not listed, and
nothing on it was changed.

**The claim must grow before this is enabled. Suggested size: 60Gi.**
`backup.size` stays 30Gi in this change: a PVC cannot shrink, so growing it is
the owner's decision.

## Measured

| What | Bytes | GB |
| --- | ---: | ---: |
| Claim size (30Gi) | 32,212,254,720 | 32.2 |
| Claim free | 15,571,353,600 | 15.6 |
| 14 nightly archives | 12,577,616,414 | 12.6 |
| Used by something else | 4,063,284,706 | 4.1 |
| Newest archive | 903,181,637 | 0.90 |
| Largest archive | 903,760,168 | 0.90 |

The 4.1 GB is the difference between the first three rows. What it is made of
is **unknown**. Hand-made and incident archives stay on the claim outside
retention and are the likely cause. Look before deleting any of it.

## Growth

| Archive | Bytes |
| --- | ---: |
| 2026-10-01 | 769,145,945 |
| 2026-12-19 | 896,064,893 |
| 2026-12-31 | 903,181,637 |

That is about 1.5 MB a day since October and 0.6 MB a day over the last 12
days. In a year an archive is then between 1.1 GB and 1.45 GB.

## Needed

Staging is the staged copy plus the `.partial`, counted as two archives. The
twelve monthly copies in a year are taken at the average of today's size and
the size in a year.

| GB | At today's size | In a year, slow growth | In a year, fast growth |
| --- | ---: | ---: | ---: |
| 14 nightly | 12.6 | 15.7 | 20.3 |
| 12 monthly | 10.8 | 12.1 | 14.1 |
| Staging | 1.8 | 2.2 | 2.9 |
| Something else | 4.1 | 4.1 | 4.1 |
| **Normal night** | **29.3** | **34.1** | **41.4** |
| 6 more held nightly (`hardMax` 20) | 5.4 | 6.7 | 8.7 |
| **During a hold** | **34.7** | **40.8** | **50.1** |

- **30Gi (32.2 GB) is too small.** A normal night would leave 2.9 GB, under
  the 10% at which the claim alert fires, and a hold would not fit.
- **50Gi (53.7 GB)** fits every case, but leaves only 3.6 GB in the worst one,
  so the alert would fire then too.
- **60Gi (64.4 GB)** leaves 14.3 GB in the worst case.

Clearing the unknown 4.1 GB would not avoid this: a hold at today's size would
still need 30.6 of 32.2 GB, and next year's sizes would not fit.
The "during a hold" row assumes `budgetBytes` lets 20 nightly archives stay;
at 16Gi today it allows fewer.

The monthly copies build up one a month, so the claim does not fill on the
first day. Growing it first avoids having to watch for the month it does.
