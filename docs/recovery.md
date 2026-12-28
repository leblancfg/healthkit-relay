---
description: >-
  How Health Relay computes its daily recovery score from Apple Watch heart rate
  variability, sleeping heart rate and sleep, and the research behind it.
---

# Recovery score

The server computes a daily **recovery score** from the night that ends that morning, and the
iPhone app and widget show it. The app shows the score and how many points each input adds
or takes away; the widget shows the last 5 days as a sparkline and the inputs against your
usual. During the day the score is [updated](#during-the-day) up to three times. Programs can read it at `GET /v1/recovery`.

It is a transparent, first version: every number below is the whole method. It is not a
medical device and says nothing about illness. It tells you how last night compares with
your own recent nights.

## What goes in

Night D is the sleep that ends on the morning of D: asleep segments that start between 18:00
the day before and noon, in your time zone. The Apple Watch's own sleep data counts first;
another app's sleep counts only on nights without the Watch's.

| Input | Measure | Compared with |
|---|---|---|
| **HRV** | mean of ln(SDNN) over every heart rate variability reading of the 24 h before you woke (2 or more readings) | your previous 60 days: z-score |
| **Sleeping heart rate** | 10th percentile of heart rate while asleep (20 samples or more). Without it, the day's resting heart rate, against its own 60 days | your previous 60 days: z-score, inverted (lower is better) |
| **Sleep** | hours asleep | a fixed 7 h: (hours − 7) / 1 h, from −3 to +1 |

Each z-score needs 14 values in its 60 days and is clipped to ±3.

## The score

    C     = 0.4 × HRV + 0.4 × sleeping HR + 0.2 × sleep     (over the inputs there are: 2 or more, one of them HRV or heart rate)
    score = 50 + 20 × C / 0.75, clamped to 0…100

**50 is a typical night for you.** Ten points are half a standard deviation, the "smallest
worthwhile change" of the sports-science literature. 0.75 is the standard deviation of C
when the HRV and heart rate deviations correlate at about 0.4, as they do in practice.

Each input's **points** are its share of `20 × C / 0.75`: 50 and the points make the score.
They are rounded so that the whole numbers add up; past 0 or 100 the score stops and the
points go on.

| Zone | Score | Meaning |
|---|---|---|
| **Green** (Good) | 40 and up | within your normal range or better (no more than half a standard deviation below usual) |
| **Amber** (Fair) | 20 to 39 | half to one and a half standard deviations below usual |
| **Red** (Low) | below 20 | more than one and a half standard deviations below usual |

**Red flags.** A sleeping wrist temperature 0.5 °C over its 60-day median, or a respiratory
rate 2.5 standard deviations over its 60-day mean, turns a green day amber and shows a
thermometer. They are rare, specific signs that are better shown than averaged in.

**Missing data.** A night without the Watch has no score (a gap in the sparkline) unless HRV
and the resting heart rate are both there. The first score comes after about two weeks of
data, once the baselines have 14 values.

## During the day

Heart rate is measured every few minutes all day, and HRV a few times. At 12:00, 16:00 and
20:00 the server compares the day's readings with **the same time of day** on your
previous 60 days, because both follow the clock:

| Input | Measure |
|---|---|
| **Heart rate** | 10th percentile over the last 4 h, from 30 minutes after waking, of one median per 5 minutes (12 of them or more, the last sample within an hour of the update): z-score, inverted |
| **HRV** | mean of ln(SDNN) over the readings since waking (2 or more): z-score |

    D     = the mean of the two z-scores, or heart rate's alone
    score = morning score + 5 × D, so 15 points at most

- It starts from the morning score each time; updates do not add up over the day.
- The low end of heart rate is what rest looks like. An hour of exercise hardly moves it,
  because the 5-minute medians give every minute the same weight however often the Watch
  measures; a heart rate that stays up all afternoon (heat, alcohol, stress, a long hard day, the start of
  a cold) does.
- Without enough recent heart rate there is no update, and the last score stands.

The adjustment is limited because daytime readings say less about recovery. In several years of one person's data,
heart rate in the last 4 hours said a little about the next night's sleeping heart rate that
the morning score did not: next to nothing at 12:00, and more by the evening, when it raised
the explained variance from 4% to 10%. It said nothing useful about the next night's HRV. So
it can move the score by less than one zone, and the morning score remains in the API.

## Why this design

- **Against your own baseline, not population norms.** HRV and resting heart rate differ
  widely between people; what carries information is the change from your own normal.
  HRV-guided training studies keep athletes training hard while HRV stays within about
  ±0.5 SD of their baseline, and prescribe easier work when it falls below (Kiviniemi 2007;
  Vesterinen 2016; Javaloyes 2019; Plews 2013; Buchheit 2014).
- **60 days.** Short enough to follow seasons, long enough that weeks of illness don't
  become "normal" (Altini, HRV4Training).
- **ln(SDNN) from all readings of the last 24 h.** The Watch stores SDNN from short readings
  taken at irregular times. Single readings depend on circadian phase and sleep stage
  (Altini; Shaffer & Ginsberg 2017), so the score pools every reading of the day before
  waking, about 10 on most days. Pooled readings track resting heart rate clearly better
  than the 2 to 4 readings inside the sleep window do.
- **Sleeping heart rate floor.** The Watch samples heart rate every few minutes all night,
  far more often than HRV. The low end of the night (the 10th percentile, robust to a few
  bad readings) moves with HRV, wrist temperature and breathing rate. Polar also weighs
  heart rate most in its overnight recovery measure.
- **HRV and heart rate weigh the same.** Commercial products disagree on which matters
  more, and equal weights are the robust choice when the evidence does not single out a
  winner (Dawes 1979).
- **Sleep at 0.2, against a fixed 7 h.** Sleep is a cause of recovery rather than a
  measure of it. Adults need 7 h or more (Watson 2015); athletes 7 to 9 h (Walsh 2021);
  and the cost of short sleep accumulates (Van Dongen 2003). A fixed target keeps chronic
  short sleep from looking normal. At 0.2, a 5-hour night moves the score by about 11
  points, one zone's worth, but can't turn a good night's physiology red on its own.
- **Temperature and breathing as flags.** Both rise around infections (Mason 2022; Miller
  2020); resting heart rate does too (Radin 2020; Mishra 2020).

During development the score was checked against several years of one person's Apple Watch
data. Nights with a raised wrist temperature or breathing rate scored clearly lower; the
score fell on the days around such a spike; and the results held with 30-day or 90-day
baselines, equal weights, or other σ values. Single nights are noisy, which is why the
widget shows five of them.

## Limits

- The Watch's automatic HRV readings are a weak signal. A morning reading with the Breathe
  (Mindfulness) app, taken the same way every day, is a much better one.
- The score does not know your training load, and has no way to tell a hard training block
  from a cold.
- The score updates when the server has the data: the app or widget sends it after
  you unlock your iPhone, and the server's archive takes it in within an hour.

## References

- Altini M, Plews D (2021). What is behind changes in resting heart rate and heart rate variability? *Sensors* 21:7932. doi:10.3390/s21237932
- Altini M. Apple Watch and heart rate variability: a complicated relationship; Determining your normal range. HRV4Training blog.
- Buchheit M (2014). Monitoring training status with HR measures: do all roads lead to Rome? *Front Physiol* 5:73. doi:10.3389/fphys.2014.00073
- Dawes RM (1979). The robust beauty of improper linear models in decision making. *Am Psychol* 34:571. doi:10.1037/0003-066x.34.7.571
- Hernando D et al. (2018). Validation of the Apple Watch for heart rate variability measurements during relax and mental stress. *Sensors* 18:2619. doi:10.3390/s18082619
- Javaloyes A et al. (2019). Training prescription guided by heart-rate variability in cycling. *IJSPP* 14:511. doi:10.1123/ijspp.2018-0122
- Kiviniemi AM et al. (2007). Endurance training guided individually by daily heart rate variability measurements. *Eur J Appl Physiol* 101:743. doi:10.1007/s00421-007-0552-2
- Mason AE et al. (2022). Detection of COVID-19 using multimodal data from a wearable device (TemPredict). *Sci Rep* 12:3463. doi:10.1038/s41598-022-07314-0
- Miller DJ et al. (2020). Analyzing changes in respiratory rate to predict the risk of COVID-19 infection. *PLOS ONE* 15:e0243693. doi:10.1371/journal.pone.0243693
- Mishra T et al. (2020). Pre-symptomatic detection of COVID-19 from smartwatch data. *Nat Biomed Eng* 4:1208. doi:10.1038/s41551-020-00640-6
- Plews DJ et al. (2013). Training adaptation and heart rate variability in elite endurance athletes. *Sports Med* 43:773. doi:10.1007/s40279-013-0071-8
- Plews DJ et al. (2014). Monitoring training with heart-rate variability: how much compliance is needed for valid assessment? *IJSPP* 9:783. doi:10.1123/ijspp.2013-0455
- Radin JM et al. (2020). Harnessing wearable device data to improve state-level real-time surveillance of influenza-like illness. *Lancet Digit Health* 2:e85. doi:10.1016/s2589-7500(19)30222-5
- Shaffer F, Ginsberg JP (2017). An overview of heart rate variability metrics and norms. *Front Public Health* 5:258. doi:10.3389/fpubh.2017.00258
- Van Dongen HPA et al. (2003). The cumulative cost of additional wakefulness. *Sleep* 26:117. doi:10.1093/sleep/26.2.117
- Vesterinen V et al. (2016). Individual endurance training prescription with heart rate variability. *MSSE* 48:1347. doi:10.1249/mss.0000000000000910
- Walsh NP et al. (2021). Sleep and the athlete: narrative review and 2021 expert consensus recommendations. *Br J Sports Med* 55:356. doi:10.1136/bjsports-2020-102025
- Watson NF et al. (2015). Recommended amount of sleep for a healthy adult. *Sleep* 38:843. doi:10.5665/sleep.4716
