package main

import (
	"encoding/json"
	"math"
	"net/http"
	"slices"
	"strings"
	"testing"
	"time"
)

// Today's updates, on synthetic days only.

// typicalDays returns the checkpoints of the days typicalNights(n) has: a low-end heart rate
// around 62 bpm and HRV around 40 ms, both present.
func typicalDays(n int) []DayInputs {
	var out []DayInputs
	for i, x := range typicalNights(n) {
		for _, h := range recoveryCheckpoints {
			out = append(out, DayInputs{Day: x.Night, Hour: h,
				HRN: 48, HRP10: f64(62 + 3*math.Sin(float64(i)*0.8+float64(h))),
				HRVN: 3, HRVLn: f64(math.Log(40 + 5*math.Sin(float64(i)*1.7+float64(h))))})
		}
	}
	return out
}

func at(d RecoveryDay, hour, min int) time.Time {
	loc, _ := time.LoadLocation("America/Toronto")
	t, _ := time.ParseInLocation("2006-01-02", d.Date, loc)
	return time.Date(t.Year(), t.Month(), t.Day(), hour, min, 0, 0, loc)
}

func pointsOf(cs map[string]*RecoveryComponent) int {
	sum := 0
	for _, c := range cs {
		sum += *c.Points
	}
	return sum
}

func TestRecoveryPointsAddUp(t *testing.T) {
	for i := range 40 {
		nights := typicalNights(74 + i)
		if i%5 == 0 { // fewer inputs: the weights are shared among those there are
			nights[len(nights)-1].SleepH = nil
		}
		d := lastDay(t, nights)
		if got := 50 + pointsOf(d.Components); got != *d.Score {
			t.Errorf("%s: 50 and the points make %d, the score is %d", d.Date, got, *d.Score)
		}
	}
	// A score at the end of the scale: the points say how far past it the night was.
	nights := typicalNights(74)
	last := &nights[73]
	last.HRVLn, last.HRP10, last.SleepH = f64(math.Log(30)), f64(58), f64(4.5)
	if d := lastDay(t, nights); *d.Score != 0 || 50+pointsOf(d.Components) >= 0 {
		t.Errorf("%+v", d)
	}
	// No score, no points.
	for _, d := range ComputeRecovery(typicalNights(10), 5) {
		for name, c := range d.Components {
			if c.Points != nil {
				t.Errorf("%s: points without a score", name)
			}
		}
	}
}

func TestRecoveryUpdates(t *testing.T) {
	morning := lastDay(t, typicalNights(74))
	days := typicalDays(74)
	today := days[len(days)-3:]

	if u := ComputeUpdates(morning, days, at(morning, 11, 59)); len(u) != 0 {
		t.Fatalf("before noon: %+v", u)
	}
	// A raised heart rate and low HRV at noon, a low heart rate at 16:00.
	today[0].HRP10, today[0].HRVLn = f64(90), f64(math.Log(15))
	today[1].HRP10, today[1].HRVN = f64(50), 1
	u := ComputeUpdates(morning, days, at(morning, 16, 0))
	if len(u) != 2 {
		t.Fatalf("at 16:00: %+v", u)
	}
	if u[0].Points != -15 || u[0].Score != *morning.Score-15 || !strings.HasSuffix(u[0].At, "T12:00:00-04:00") || len(u[0].Components) != 2 {
		t.Errorf("noon: %+v", u[0])
	}
	// From the morning's score again, not from noon's; one HRV reading does not count.
	if u[1].Points != 15 || u[1].Score != *morning.Score+15 || len(u[1].Components) != 1 {
		t.Errorf("16:00: %+v", u[1])
	}
	for _, x := range u {
		if pointsOf(x.Components) != x.Points {
			t.Errorf("points do not add up: %+v", x)
		}
		if x.Zone != recoveryZone(x.Score) {
			t.Errorf("zone: %+v", x)
		}
	}

	// Too few heart rate samples, or none by then: no update, and the others stand.
	today[0].HRN = minDayHR - 1
	if u := ComputeUpdates(morning, days, at(morning, 23, 0)); len(u) != 2 || !strings.Contains(u[0].At, "T16:00") {
		t.Errorf("without noon: %+v", u)
	}
	// Under 14 days of baseline: none.
	if u := ComputeUpdates(morning, days[len(days)-3*13:], at(morning, 23, 0)); len(u) != 0 {
		t.Errorf("without a baseline: %+v", u)
	}
	// No morning score: nothing to update.
	if u := ComputeUpdates(RecoveryDay{Date: morning.Date}, days, at(morning, 23, 0)); u != nil {
		t.Errorf("without a score: %+v", u)
	}
	// A flag still caps the zone, and the scale still ends at 100.
	morning.Flags = []string{"temperature"}
	if u := ComputeUpdates(morning, days, at(morning, 16, 0)); u[0].Zone != "amber" {
		t.Errorf("flagged: %+v", u[0])
	}
	*morning.Components["hrv"].Points += 60
	if u := ComputeUpdates(morning, days, at(morning, 16, 0)); u[0].Score != 100 {
		t.Errorf("past the end of the scale: %+v", u[0])
	}
}

// The endpoint in the evening of Feb 4: daytime heart rate on every day until then, higher
// than usual that afternoon, and nothing after 18:00.
func TestRecoveryUpdatesEndpoint(t *testing.T) {
	ts, s, upload := recoveryFixture(t)
	loc, _ := time.LoadLocation("America/Toronto")
	var samples []string
	for i := range 35 {
		day := time.Date(2026, 1, 1+i, 0, 0, 0, 0, loc)
		for m := 6 * 60; m < 18*60; m += 10 {
			v := 65 + 2*math.Sin(float64(i))
			if i == 34 && m >= 12*60 {
				v = 85
			}
			if m < 7*60 {
				v = 150 // the first half hour after waking does not count
			}
			ts := day.Add(time.Duration(m) * time.Minute).UTC().Format(time.RFC3339)
			samples = append(samples, fixtureSample(hrType, "quantity", ts, ts, v, "count/min", watchSrc))
		}
	}
	// An hour's workout that morning, a sample every 5 seconds: far more samples than the rest
	// of the morning has, and still only an hour of it.
	for sec := 0; sec < 3600; sec += 5 {
		ts := time.Date(2026, 2, 4, 10, 0, sec, 0, loc).UTC().Format(time.RFC3339)
		samples = append(samples, fixtureSample(hrType, "quantity", ts, ts, 160, "count/min", watchSrc))
	}
	for i := 0; i < len(samples); i += 400 {
		mustPost(t, ts.URL, upload, `{"version":2,"samples":[`+strings.Join(samples[i:min(i+400, len(samples))], ",")+`],"records":[],"deletions":[]}`)
	}
	if _, err := s.Archive.Flush(t.Context(), true); err != nil {
		t.Fatal(err)
	}
	s.Query.now = func() time.Time { return time.Date(2026, 2, 4, 21, 0, 0, 0, loc) }
	resp, body := call(t, http.MethodGet, ts.URL+"/v1/recovery?tz=America/Toronto", upload, nil)
	if resp.StatusCode != 200 {
		t.Fatalf("%d %s", resp.StatusCode, body)
	}
	var r RecoveryResponse
	if err := json.Unmarshal(body, &r); err != nil {
		t.Fatal(err)
	}
	d := r.Days[len(r.Days)-1]
	if d.Date != "2026-02-04" || d.Score == nil || len(d.Updates) != 2 {
		t.Fatalf("20:00 has no recent heart rate, so two updates: %s", body)
	}
	noon, four := d.Updates[0], d.Updates[1]
	if noon.At != "2026-02-04T12:00:00-05:00" || noon.Components["hr"].Value > 70 {
		t.Errorf("noon, after a workout: %+v %+v", noon, noon.Components["hr"])
	}
	if four.Components["hr"].Value != 85 || four.Points != -15 || four.Score != *d.Score-15 || four.Zone == "green" {
		t.Errorf("16:00: %+v %+v", four, four.Components["hr"])
	}
	if slices.ContainsFunc(r.Days[:len(r.Days)-1], func(d RecoveryDay) bool { return d.Updates != nil }) {
		t.Errorf("updates on a past day: %s", body)
	}
}
