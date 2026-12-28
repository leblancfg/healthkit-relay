package main

import (
	"fmt"
	"math"
	"strings"
	"time"
)

// Today's recovery score, updated through the day.
//
// The morning score covers the night. At 12:00, 16:00 and 20:00 local time the day's readings
// adjust it, each compared with the same time of day on the previous 60 days (heart rate and
// HRV both follow the clock, so an afternoon is only like other afternoons):
//
//	hr  = 10th percentile of heart rate over the last 4 h, from 30 min after waking, one
//	      median per 5 minutes (12 of them or more, the last sample within an hour of the
//	      update)
//	hrv = mean of ln(SDNN) over the readings since waking (2 or more)
//
// D is the mean of the two z-scores (heart rate inverted), or heart rate's alone; without
// heart rate there is no update. The adjustment is 5 D points, so 15 at most: less than one
// zone. It starts from the morning score each time and does not add up over the day.
//
// The low end of heart rate is what rest looks like. The Watch samples every few minutes at
// rest and every few seconds in a workout, so without the 5-minute medians one workout would
// outnumber the rest of the afternoon.

// recoveryCheckpoints are the local hours at which today's score is updated.
var recoveryCheckpoints = []int{12, 16, 20}

const (
	dayPointsPerSD   = 5
	dayWindow        = 4 * time.Hour
	dayAfterWaking   = 30 * time.Minute
	dayLatestWithin  = time.Hour
	dayHRBucket      = 5 * time.Minute
	minDayHR         = 12
	minDayHRVReading = 2
)

// DayInputs is what the hours before one checkpoint of one day contribute.
type DayInputs struct {
	Day   string   `json:"day"` // YYYY-MM-DD
	Hour  int      `json:"hour"`
	HRN   int      `json:"hr_n"` // 5-minute medians
	HRP10 *float64 `json:"hr_p10"`
	HRVN  int      `json:"hrv_n"`
	HRVLn *float64 `json:"hrv_ln"`
}

// RecoveryUpdate is today's score as of a time of day.
type RecoveryUpdate struct {
	At         string                        `json:"at"` // RFC 3339, in the caller's zone
	Score      int                           `json:"score"`
	Zone       string                        `json:"zone"`
	Points     int                           `json:"points"` // added to the morning score, or taken from it
	Components map[string]*RecoveryComponent `json:"components"`
}

// recoveryDaySQL returns one row per day and checkpoint, for days with a night's sleep. Heart
// rate that stops more than an hour before the checkpoint counts as not in yet.
func recoveryDaySQL(loc *time.Location, first, last time.Time) string {
	q := newRecoveryQuery(loc, first, last)
	hours := strings.Trim(strings.ReplaceAll(fmt.Sprint(recoveryCheckpoints), " ", ", "), "[]")
	return fmt.Sprintf(`WITH %[1]s,
cp AS (
  SELECT night AS day, h AS hour, we, CAST(night AS TIMESTAMP) + to_hours(h) AS t1
  FROM nights, (SELECT unnest([%[2]s]) AS h) WHERE night BETWEEN DATE %[3]s AND DATE %[4]s
),
hr AS (SELECT %[5]s AS t, value AS v FROM samples WHERE %[6]s AND source_bundle LIKE 'com.apple.health.%%'),
hrv AS (SELECT %[5]s AS t, value AS v FROM samples WHERE %[7]s AND value > 0),
hr_b AS (
  SELECT cp.day, cp.hour, cp.t1, median(hr.v) AS v, max(hr.t) AS t
  FROM cp JOIN hr ON hr.t >= greatest(cp.we + INTERVAL %[8]d MINUTE, cp.t1 - INTERVAL %[9]d MINUTE) AND hr.t < cp.t1
  GROUP BY cp.day, cp.hour, cp.t1, time_bucket(INTERVAL %[11]d MINUTE, hr.t)
),
hr_c AS (
  SELECT day, hour, count(*) AS hr_n, quantile_cont(v, 0.1) AS hr_p10
  FROM hr_b GROUP BY day, hour, t1 HAVING max(t) >= t1 - INTERVAL %[10]d MINUTE
),
hrv_c AS (
  SELECT cp.day, cp.hour, count(*) AS hrv_n, avg(ln(hrv.v)) AS hrv_ln
  FROM cp JOIN hrv ON hrv.t > cp.we AND hrv.t < cp.t1 GROUP BY cp.day, cp.hour
)
SELECT strftime(cp.day, '%%Y-%%m-%%d') AS day, cp.hour, coalesce(hr_n, 0) AS hr_n, hr_p10, coalesce(hrv_n, 0) AS hrv_n, hrv_ln
FROM cp LEFT JOIN hr_c USING (day, hour) LEFT JOIN hrv_c USING (day, hour)
ORDER BY 1, 2`,
		q.nights(), hours, sqlString(first.Format("2006-01-02")), sqlString(last.Format("2006-01-02")),
		q.local("start"), q.samples(typeHR), q.samples(typeHRV),
		int(dayAfterWaking.Minutes()), int(dayWindow.Minutes()), int(dayLatestWithin.Minutes()),
		int(dayHRBucket.Minutes()))
}

// ComputeUpdates returns the updates of the day `morning` scores, up to now (in the caller's
// zone). windows holds that day and the 60 before it; days without sleep data are absent.
func ComputeUpdates(morning RecoveryDay, windows []DayInputs, now time.Time) []RecoveryUpdate {
	if morning.Score == nil {
		return nil
	}
	// The morning's points before the score is limited to 0..100, so the parts still add up.
	base := 50
	for _, c := range morning.Components {
		if c.Points != nil {
			base += *c.Points
		}
	}
	var out []RecoveryUpdate
	for _, hour := range recoveryCheckpoints {
		at := time.Date(now.Year(), now.Month(), now.Day(), hour, 0, 0, 0, now.Location())
		if at.After(now) {
			break
		}
		var hr, hrv []*float64
		var today *DayInputs
		for i := range windows {
			x := &windows[i]
			if x.Hour != hour || x.Day > morning.Date {
				continue
			}
			if x.Day == morning.Date {
				today = x
			}
			hr = append(hr, atLeast(x.HRP10, x.HRN, minDayHR))
			hrv = append(hrv, atLeast(x.HRVLn, x.HRVN, minDayHRVReading))
		}
		if today == nil {
			continue
		}
		i := len(hr) - 1
		if hr[i] == nil {
			continue
		}
		b, ok := baselineOf(hr, i)
		if !ok {
			continue
		}
		z := clip(-(*hr[i]-b.mean)/b.sd, -zClip, zClip)
		parts := []*RecoveryComponent{{Value: round1(*hr[i]), Unit: "bpm", Baseline: ptr(round1(b.mean)), Z: round2(z), Source: "day"}}
		zs := []float64{z}
		components := map[string]*RecoveryComponent{"hr": parts[0]}
		if hrv[i] != nil {
			if b, ok := baselineOf(hrv, i); ok {
				z := clip((*hrv[i]-b.mean)/b.sd, -zClip, zClip)
				c := &RecoveryComponent{Value: round1(math.Exp(*hrv[i])), Unit: "ms", Baseline: ptr(round1(math.Exp(b.mean))),
					Z: round2(z), Source: "day"}
				parts, zs = append(parts, c), append(zs, z)
				components["hrv"] = c
			}
		}
		exact := make([]float64, len(zs))
		for j, z := range zs {
			exact[j] = dayPointsPerSD * z / float64(len(zs))
		}
		points := wholePoints(exact)
		total := 0
		for j, c := range parts {
			c.Points = &points[j]
			total += points[j]
		}
		score := int(clip(float64(base+total), 0, 100))
		out = append(out, RecoveryUpdate{At: at.Format(time.RFC3339), Score: score, Zone: zoneWithFlags(score, morning.Flags),
			Points: total, Components: components})
	}
	return out
}

// atLeast is v if it rests on n readings or more.
func atLeast(v *float64, have, n int) *float64 {
	if have < n {
		return nil
	}
	return v
}
