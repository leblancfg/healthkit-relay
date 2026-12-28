package main

import (
	"context"
	"encoding/json"
	"fmt"
	"math"
	"net/http"
	"sort"
	"strconv"
	"sync"
	"time"
)

// GET /v1/recovery: a daily recovery score from last night's heart rate variability,
// sleeping heart rate and sleep duration, each against the person's own recent baseline.
// The widget shows it; docs/recovery.md explains the method and the research behind it.
//
// Night D is the sleep that ends on the morning of D (asleep segments starting between
// 18:00 the day before and noon, in the caller's time zone). For each night:
//
//   hrv   = mean of ln(SDNN) over the HRV readings of the 24 h before waking (2 or more)
//   hr    = 10th percentile of heart rate while asleep (20 samples or more); without it,
//           the day's resting heart rate stands in, against its own baseline
//   sleep = hours asleep
//
// hrv and hr become z-scores against the previous 60 days (14 values needed); sleep is
// scored against a fixed 7 h target, (h - 7) / 1 h, clipped to [-3, +1], so that chronic
// short sleep never looks normal. z-scores are clipped to ±3. The composite
// C = 0.4 hrv + 0.4 hr(inverted) + 0.2 sleep, over the components there are (2 or more,
// one of them hrv or hr), and score = 50 + 20 C / 0.75, clamped to 0..100: 50 is a typical
// night, 10 points are half a standard deviation (the smallest worthwhile change).
// Zones: green 40 and up, amber 20 to 39, red below 20. A wrist temperature 0.5 °C over
// its 60-day median, or a respiratory rate 2.5 SD over its mean, caps the zone at amber.
//
// Through the day, today's score is updated at 12:00, 16:00 and 20:00 (recovery_day.go).
//
// The route exists only with the query API (-query-duckdb). Any valid token may call it, a
// paired device's too: it returns a few derived numbers per day, not samples.

const (
	recoveryBaselineDays = 60
	recoveryMinBaseline  = 14
	recoveryMaxDays      = 14
	recoveryDefaultDays  = 5
	recoveryCacheFor     = 5 * time.Minute

	weightHRV   = 0.4
	weightHR    = 0.4
	weightSleep = 0.2
	// compositeSD is the standard deviation of the weighted composite when the HRV and heart
	// rate deviations correlate at about 0.4, as they do in practice (0.71 to 0.78).
	compositeSD = 0.75
	// pointsPerSD: one standard deviation of the composite, in points.
	pointsPerSD = 20

	sleepTargetHours = 7.0
	sleepScaleHours  = 1.0
	minSleepHours    = 2.0
	minHRVReadings   = 2
	minSleepingHR    = 20
	zClip            = 3.0

	zoneGreenFrom = 40
	zoneAmberFrom = 20

	flagTempDelta = 0.5 // °C over the 60-day median
	flagRespZ     = 2.5
)

const (
	typeSleep    = "HKCategoryTypeIdentifierSleepAnalysis"
	typeHRV      = "HKQuantityTypeIdentifierHeartRateVariabilitySDNN"
	typeHR       = "HKQuantityTypeIdentifierHeartRate"
	typeRHR      = "HKQuantityTypeIdentifierRestingHeartRate"
	typeWristT   = "HKQuantityTypeIdentifierAppleSleepingWristTemperature"
	typeRespRate = "HKQuantityTypeIdentifierRespiratoryRate"
)

// NightInputs is what one night contributes, as the query returns it.
type NightInputs struct {
	Night  string   `json:"night"` // YYYY-MM-DD, the wake date
	SleepH *float64 `json:"sleep_h"`
	HRVN   int      `json:"hrv_n"`
	HRVLn  *float64 `json:"hrv_ln"`
	HRN    int      `json:"hr_n"`
	HRP10  *float64 `json:"hr_p10"`
	RHR    *float64 `json:"rhr"`
	WristC *float64 `json:"wrist_c"`
	Resp   *float64 `json:"resp"`
}

// RecoveryComponent is one input of a day's score, with its baseline.
type RecoveryComponent struct {
	Value    float64  `json:"value"`
	Unit     string   `json:"unit"`
	Baseline *float64 `json:"baseline,omitempty"` // the 60-day mean (geometric for HRV), or the sleep target
	Z        float64  `json:"z"`                  // + is better for recovery, whatever the unit's direction
	Points   *int     `json:"points,omitempty"`   // what it adds to the score, or takes from it (unset without a score)
	Source   string   `json:"source,omitempty"`   // hr: "sleep" or "resting"
}

// RecoveryDay is one day of GET /v1/recovery.
type RecoveryDay struct {
	Date       string                        `json:"date"`
	Score      *int                          `json:"score"` // null: not enough data that night
	Zone       string                        `json:"zone,omitempty"`
	Flags      []string                      `json:"flags,omitempty"` // "temperature", "respiratory_rate"
	Components map[string]*RecoveryComponent `json:"components"`
	Missing    []string                      `json:"missing,omitempty"` // "sleep", "hrv", "hr", "baseline"
	Updates    []RecoveryUpdate              `json:"updates,omitempty"` // today only, oldest first; the last one is the score now
}

// RecoveryResponse is the body of GET /v1/recovery.
type RecoveryResponse struct {
	TZ      string        `json:"tz"`
	Updated string        `json:"updated"`
	Method  string        `json:"method"`
	Zones   RecoveryZones `json:"zones"`
	Days    []RecoveryDay `json:"days"` // oldest first, the last one is today
}

type RecoveryZones struct {
	Green int `json:"green"` // from this score up
	Amber int `json:"amber"`
}

const recoveryMethod = "v1: 0.4 HRV + 0.4 sleeping HR + 0.2 sleep vs 60-day baselines; day updates up to 15 points"

// --- the query

// recoveryQuery is what the recovery queries share: the zone and the span of samples read.
type recoveryQuery struct {
	tz     string
	lo, hi time.Time
}

func newRecoveryQuery(loc *time.Location, first, last time.Time) recoveryQuery {
	return recoveryQuery{
		tz: sqlString(loc.String()),
		// Samples from 2 days before the first night (its sleep starts the evening before, and
		// HRV looks 24 h back) to the day after the last.
		lo: time.Date(first.Year(), first.Month(), first.Day(), 0, 0, 0, 0, loc).Add(-48 * time.Hour),
		hi: time.Date(last.Year(), last.Month(), last.Day(), 0, 0, 0, 0, loc).Add(48 * time.Hour),
	}
}

// samples is the WHERE clause for one type in the span.
func (q recoveryQuery) samples(typ string) string {
	return fmt.Sprintf("type = %s AND month BETWEEN %s AND %s AND start >= %s AND start < %s",
		sqlString(typ), sqlString(q.lo.UTC().Format("2006-01")), sqlString(q.hi.UTC().Format("2006-01")), sqlTime(q.lo), sqlTime(q.hi))
}

func (q recoveryQuery) local(col string) string { return fmt.Sprintf("timezone(%s, %s)", q.tz, col) }

func (q recoveryQuery) night(col string) string {
	return fmt.Sprintf("CAST(%s + INTERVAL 6 HOUR AS DATE)", q.local(col))
}

// nights is the chain of CTEs that ends in nights(night, sleep_h, ws, we): each night's hours
// asleep, when sleep started and when it ended, in local time.
func (q recoveryQuery) nights() string {
	return fmt.Sprintf(`seg AS (
  SELECT %[1]s AS s, %[2]s AS e, %[3]s AS night,
         CASE WHEN source_bundle LIKE 'com.apple.health.%%' THEN 0 ELSE 1 END AS prio
  FROM samples WHERE %[4]s AND value IN (1, 3, 4, 5) AND hour(%[1]s + INTERVAL 6 HOUR) < 18
),
best AS (SELECT night, min(prio) AS prio FROM seg GROUP BY night),
seg2 AS (SELECT seg.* FROM seg JOIN best USING (night, prio)),
ord AS (SELECT *, max(e) OVER (PARTITION BY night ORDER BY s ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) AS prev_e FROM seg2),
isl AS (SELECT *, sum(CASE WHEN prev_e IS NULL OR s > prev_e THEN 1 ELSE 0 END) OVER (PARTITION BY night ORDER BY s) AS g FROM ord),
merged AS (SELECT night, min(s) AS s, max(e) AS e FROM isl GROUP BY night, g),
nights AS (SELECT night, sum(epoch(e) - epoch(s)) / 3600.0 AS sleep_h, min(s) AS ws, max(e) AS we FROM merged GROUP BY night)`,
		q.local("start"), q.local(`"end"`), q.night("start"), q.samples(typeSleep))
}

// recoverySQL returns one row per night from first to last (wake dates in loc), with what
// the score needs. Every value in it is the server's own: dates and a checked zone name.
func recoverySQL(loc *time.Location, first, last time.Time) string {
	q := newRecoveryQuery(loc, first, last)
	f, local, night := q.samples, q.local, q.night
	from, to := sqlString(first.Format("2006-01-02")), sqlString(last.Format("2006-01-02"))
	return fmt.Sprintf(`WITH %[1]s,
hrv AS (SELECT %[2]s AS t, value AS v FROM samples WHERE %[3]s AND value > 0),
hrv_n AS (
  SELECT n.night, count(*) AS hrv_n, avg(ln(h.v)) AS hrv_ln
  FROM nights n JOIN hrv h ON h.t > n.we - INTERVAL 24 HOUR AND h.t <= n.we GROUP BY n.night
),
hr AS (SELECT %[2]s AS t, value AS v FROM samples WHERE %[4]s AND source_bundle LIKE 'com.apple.health.%%'),
hr_n AS (
  SELECT n.night, count(*) AS hr_n, quantile_cont(h.v, 0.1) AS hr_p10
  FROM nights n JOIN hr h ON h.t >= n.ws AND h.t <= n.we GROUP BY n.night
),
rhr AS (SELECT CAST(%[2]s AS DATE) AS night, avg(value) AS rhr FROM samples WHERE %[5]s AND source_bundle LIKE 'com.apple.health.%%' GROUP BY 1),
temp AS (SELECT %[6]s AS night, avg(value) AS wrist_c FROM samples WHERE %[7]s GROUP BY 1),
rr AS (
  SELECT n.night, avg(r.value) AS resp
  FROM nights n JOIN (SELECT %[2]s AS t, value FROM samples WHERE %[8]s) r ON r.t BETWEEN n.ws AND n.we GROUP BY n.night
),
days AS (SELECT CAST(d AS DATE) AS night FROM range(DATE %[9]s, DATE %[10]s + INTERVAL 1 DAY, INTERVAL 1 DAY) t(d))
SELECT strftime(days.night, '%%Y-%%m-%%d') AS night, nights.sleep_h, coalesce(hrv_n.hrv_n, 0) AS hrv_n, hrv_n.hrv_ln,
       coalesce(hr_n.hr_n, 0) AS hr_n, hr_n.hr_p10, rhr.rhr, temp.wrist_c, rr.resp
FROM days LEFT JOIN nights USING (night) LEFT JOIN hrv_n USING (night) LEFT JOIN hr_n USING (night)
LEFT JOIN rhr USING (night) LEFT JOIN temp USING (night) LEFT JOIN rr USING (night)
ORDER BY 1`,
		q.nights(), local("start"), f(typeHRV), f(typeHR), f(typeRHR), night("start"), f(typeWristT), f(typeRespRate),
		from, to)
}

// --- the score

type baseline struct{ mean, sd float64 }

// baselineOf returns the mean and sample SD of the values of the window days before i
// (exclusive), or false with fewer than recoveryMinBaseline values.
func baselineOf(vals []*float64, i int) (baseline, bool) {
	var xs []float64
	for j := max(0, i-recoveryBaselineDays); j < i; j++ {
		if vals[j] != nil {
			xs = append(xs, *vals[j])
		}
	}
	if len(xs) < recoveryMinBaseline {
		return baseline{}, false
	}
	var m float64
	for _, x := range xs {
		m += x
	}
	m /= float64(len(xs))
	var v float64
	for _, x := range xs {
		v += (x - m) * (x - m)
	}
	sd := math.Sqrt(v / float64(len(xs)-1))
	return baseline{m, sd}, sd > 0
}

func medianBefore(vals []*float64, i int) (float64, bool) {
	var xs []float64
	for j := max(0, i-recoveryBaselineDays); j < i; j++ {
		if vals[j] != nil {
			xs = append(xs, *vals[j])
		}
	}
	if len(xs) < recoveryMinBaseline {
		return 0, false
	}
	sort.Float64s(xs)
	n := len(xs)
	if n%2 == 1 {
		return xs[n/2], true
	}
	return (xs[n/2-1] + xs[n/2]) / 2, true
}

func clip(x, lo, hi float64) float64 { return math.Max(lo, math.Min(hi, x)) }

func round1(x float64) float64 { return math.Round(x*10) / 10 }

// Zone returns the zone of a score.
func recoveryZone(score int) string {
	switch {
	case score >= zoneGreenFrom:
		return "green"
	case score >= zoneAmberFrom:
		return "amber"
	default:
		return "red"
	}
}

// zoneWithFlags is the zone of a score on a day with these flags: any flag caps it at amber.
func zoneWithFlags(score int, flags []string) string {
	zone := recoveryZone(score)
	if len(flags) > 0 && zone == "green" {
		return "amber"
	}
	return zone
}

// wholePoints rounds the inputs' shares of a score to whole points that add up to the rounded
// total, so that 50 plus the points shown is the score shown (largest remainder).
func wholePoints(exact []float64) []int {
	out := make([]int, len(exact))
	var sum float64
	left := 0
	for i, x := range exact {
		sum += x
		out[i] = int(math.Floor(x))
		left -= out[i]
	}
	// Rounded with the 50, as the score is.
	left += int(math.Round(50+sum)) - 50
	order := make([]int, len(exact))
	for i := range order {
		order[i] = i
	}
	sort.SliceStable(order, func(a, b int) bool {
		return exact[order[a]]-math.Floor(exact[order[a]]) > exact[order[b]]-math.Floor(exact[order[b]])
	})
	for _, i := range order[:max(0, min(left, len(order)))] {
		out[i]++
	}
	return out
}

// ComputeRecovery scores the last `days` of nights (consecutive days, oldest first; the
// ones before are the baseline).
func ComputeRecovery(nights []NightInputs, days int) []RecoveryDay {
	n := len(nights)
	hrv := make([]*float64, n)
	hrf := make([]*float64, n)
	rhr := make([]*float64, n)
	temp := make([]*float64, n)
	resp := make([]*float64, n)
	for i, x := range nights {
		if x.HRVLn != nil && x.HRVN >= minHRVReadings {
			hrv[i] = x.HRVLn
		}
		if x.HRP10 != nil && x.HRN >= minSleepingHR {
			hrf[i] = x.HRP10
		}
		rhr[i], temp[i], resp[i] = x.RHR, x.WristC, x.Resp
	}
	out := make([]RecoveryDay, 0, days)
	for i := max(0, n-days); i < n; i++ {
		x := nights[i]
		day := RecoveryDay{Date: x.Night, Components: map[string]*RecoveryComponent{}}
		type part struct {
			c    *RecoveryComponent
			z, w float64
		}
		var parts []part
		noBaseline := false

		if hrv[i] != nil {
			if b, ok := baselineOf(hrv, i); ok {
				z := clip((*hrv[i]-b.mean)/b.sd, -zClip, zClip)
				day.Components["hrv"] = &RecoveryComponent{Value: round1(math.Exp(*hrv[i])), Unit: "ms",
					Baseline: ptr(round1(math.Exp(b.mean))), Z: round2(z)}
				parts = append(parts, part{day.Components["hrv"], z, weightHRV})
			} else {
				noBaseline = true
			}
		} else {
			day.Missing = append(day.Missing, "hrv")
		}

		hrDone := false
		if hrf[i] != nil {
			if b, ok := baselineOf(hrf, i); ok {
				z := clip(-(*hrf[i]-b.mean)/b.sd, -zClip, zClip)
				day.Components["hr"] = &RecoveryComponent{Value: round1(*hrf[i]), Unit: "bpm", Baseline: ptr(round1(b.mean)),
					Z: round2(z), Source: "sleep"}
				parts = append(parts, part{day.Components["hr"], z, weightHR})
				hrDone = true
			} else {
				noBaseline = true
			}
		}
		if !hrDone && rhr[i] != nil {
			if b, ok := baselineOf(rhr, i); ok {
				z := clip(-(*rhr[i]-b.mean)/b.sd, -zClip, zClip)
				day.Components["hr"] = &RecoveryComponent{Value: round1(*rhr[i]), Unit: "bpm", Baseline: ptr(round1(b.mean)),
					Z: round2(z), Source: "resting"}
				parts = append(parts, part{day.Components["hr"], z, weightHR})
				hrDone = true
			} else {
				noBaseline = true
			}
		}
		if !hrDone && hrf[i] == nil && rhr[i] == nil {
			day.Missing = append(day.Missing, "hr")
		}

		if x.SleepH != nil && *x.SleepH >= minSleepHours {
			z := clip((*x.SleepH-sleepTargetHours)/sleepScaleHours, -zClip, 1)
			day.Components["sleep"] = &RecoveryComponent{Value: round2(*x.SleepH), Unit: "h", Baseline: ptr(sleepTargetHours), Z: round2(z)}
			parts = append(parts, part{day.Components["sleep"], z, weightSleep})
		} else {
			day.Missing = append(day.Missing, "sleep")
		}
		if noBaseline {
			day.Missing = append(day.Missing, "baseline")
		}

		_, hasHRV := day.Components["hrv"]
		_, hasHR := day.Components["hr"]
		if len(parts) >= 2 && (hasHRV || hasHR) {
			var c, w float64
			for _, p := range parts {
				c += p.z * p.w
				w += p.w
			}
			c /= w
			exact := make([]float64, len(parts))
			for i, p := range parts {
				exact[i] = pointsPerSD * p.z * p.w / w / compositeSD
			}
			points := wholePoints(exact)
			for i, p := range parts {
				p.c.Points = &points[i]
			}
			s := int(math.Round(clip(50+pointsPerSD*c/compositeSD, 0, 100)))
			day.Score = &s
			if temp[i] != nil {
				if m, ok := medianBefore(temp, i); ok && *temp[i]-m >= flagTempDelta {
					day.Flags = append(day.Flags, "temperature")
				}
			}
			if resp[i] != nil {
				if b, ok := baselineOf(resp, i); ok && (*resp[i]-b.mean)/b.sd >= flagRespZ {
					day.Flags = append(day.Flags, "respiratory_rate")
				}
			}
			day.Zone = zoneWithFlags(s, day.Flags)
		}
		out = append(out, day)
	}
	return out
}

func round2(x float64) float64 { return math.Round(x*100) / 100 }

// --- the handler

type recoveryCache struct {
	mu      sync.Mutex
	entries map[string]recoveryCached
}

type recoveryCached struct {
	at   time.Time
	body []byte
}

func (s *Server) recovery(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.caller(r); !ok {
		s.unauthorized(w, r)
		return
	}
	q := r.URL.Query()
	loc, err := parseTZ(q.Get("tz"))
	if err != nil {
		s.queryError(w, err)
		return
	}
	days := recoveryDefaultDays
	if v := q.Get("days"); v != "" {
		if days, err = strconv.Atoi(v); err != nil || days < 1 || days > recoveryMaxDays {
			s.queryError(w, badParam("days must be 1 to %d", recoveryMaxDays))
			return
		}
	}
	now := s.Query.now()
	key := loc.String() + "/" + strconv.Itoa(days)
	s.recoveryCache.mu.Lock()
	if c, ok := s.recoveryCache.entries[key]; ok && now.Sub(c.at) < recoveryCacheFor && now.In(loc).YearDay() == c.at.In(loc).YearDay() {
		s.recoveryCache.mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Cache-Control", "no-store")
		w.Write(c.body)
		return
	}
	s.recoveryCache.mu.Unlock()

	resp, err := s.computeRecovery(r.Context(), loc, now, days)
	if err != nil {
		s.queryError(w, err)
		return
	}
	body, _ := json.Marshal(resp)
	body = append(body, '\n')
	s.recoveryCache.mu.Lock()
	if s.recoveryCache.entries == nil {
		s.recoveryCache.entries = map[string]recoveryCached{}
	}
	s.recoveryCache.entries[key] = recoveryCached{at: now, body: body}
	s.recoveryCache.mu.Unlock()
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.Write(body)
}

func (s *Server) computeRecovery(ctx context.Context, loc *time.Location, now time.Time, days int) (RecoveryResponse, error) {
	today := now.In(loc)
	last := time.Date(today.Year(), today.Month(), today.Day(), 0, 0, 0, 0, time.UTC)
	first := last.AddDate(0, 0, -(days - 1 + recoveryBaselineDays))
	var nights []NightInputs
	err := s.Query.db.Query(ctx, recoverySQL(loc, first, last), func(row json.RawMessage) error {
		var x NightInputs
		if err := json.Unmarshal(row, &x); err != nil {
			return err
		}
		nights = append(nights, x)
		return nil
	})
	if err != nil {
		return RecoveryResponse{}, err
	}
	scored := ComputeRecovery(nights, days)
	if n := len(scored); n > 0 && scored[n-1].Score != nil && today.Hour() >= recoveryCheckpoints[0] {
		var windows []DayInputs
		// Only what today's updates need: the baseline and today.
		err := s.Query.db.Query(ctx, recoveryDaySQL(loc, last.AddDate(0, 0, -recoveryBaselineDays), last), func(row json.RawMessage) error {
			var x DayInputs
			if err := json.Unmarshal(row, &x); err != nil {
				return err
			}
			windows = append(windows, x)
			return nil
		})
		if err != nil {
			return RecoveryResponse{}, err
		}
		scored[n-1].Updates = ComputeUpdates(scored[n-1], windows, today)
	}
	return RecoveryResponse{TZ: loc.String(), Updated: today.Format(time.RFC3339), Method: recoveryMethod,
		Zones: RecoveryZones{Green: zoneGreenFrom, Amber: zoneAmberFrom}, Days: scored}, nil
}
