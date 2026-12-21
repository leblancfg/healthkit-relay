package main

import (
	"context"
	"encoding/json"
	"math"
	"net/http"
	"net/http/httptest"
	"net/url"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
)

// The recovery score, on synthetic nights only.

func f64(x float64) *float64 { return &x }

// typicalNights returns n nights that vary around HRV 50 ms, sleeping HR 50 bpm, RHR 55 bpm
// and 7.5 h of sleep, with every input present.
func typicalNights(n int) []NightInputs {
	start := time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)
	out := make([]NightInputs, n)
	for i := range out {
		out[i] = NightInputs{
			Night:  start.AddDate(0, 0, i).Format("2006-01-02"),
			SleepH: f64(7.5 + 0.5*math.Sin(float64(i))),
			HRVN:   8, HRVLn: f64(math.Log(50 + 8*math.Sin(float64(i)*1.3))),
			HRN: 45, HRP10: f64(50 + 2*math.Sin(float64(i)*0.7+1)),
			RHR:    f64(55 + 2*math.Cos(float64(i))),
			WristC: f64(35 + 0.1*math.Sin(float64(i)*0.9)),
			Resp:   f64(14 + 0.5*math.Sin(float64(i)*1.1)),
		}
	}
	return out
}

func lastDay(t *testing.T, nights []NightInputs) RecoveryDay {
	t.Helper()
	days := ComputeRecovery(nights, 5)
	if len(days) != 5 {
		t.Fatalf("%d days", len(days))
	}
	if days[4].Date != nights[len(nights)-1].Night {
		t.Fatalf("last day %s, want %s", days[4].Date, nights[len(nights)-1].Night)
	}
	return days[4]
}

func TestRecoveryTypicalNight(t *testing.T) {
	nights := typicalNights(74)
	// Last night at the baseline: HRV and HR at their means, 7.5 h of sleep.
	last := &nights[73]
	last.HRVLn = f64(meanOf(nights[13:73], func(x NightInputs) *float64 { return x.HRVLn }))
	last.HRP10 = f64(meanOf(nights[13:73], func(x NightInputs) *float64 { return x.HRP10 }))
	last.SleepH = f64(7.5)
	d := lastDay(t, nights)
	// Sleep 0.5 h over the target: z +0.5, weight 0.2, so 50 + 20 * 0.1 / 0.75 = 52.7.
	if d.Score == nil || *d.Score != 53 || d.Zone != "green" || len(d.Flags) != 0 || len(d.Missing) != 0 {
		t.Fatalf("%+v", d)
	}
	if c := d.Components["hrv"]; c == nil || c.Unit != "ms" || math.Abs(c.Z) > 0.01 || c.Baseline == nil || math.Abs(c.Value-*c.Baseline) > 0.2 {
		t.Errorf("hrv %+v", c)
	}
	if c := d.Components["hr"]; c == nil || c.Source != "sleep" || c.Unit != "bpm" {
		t.Errorf("hr %+v", c)
	}
	if c := d.Components["sleep"]; c == nil || c.Z != 0.5 || *c.Baseline != 7 {
		t.Errorf("sleep %+v", c)
	}
}

func meanOf(xs []NightInputs, f func(NightInputs) *float64) float64 {
	var s float64
	for _, x := range xs {
		s += *f(x)
	}
	return s / float64(len(xs))
}

func TestRecoveryBadNight(t *testing.T) {
	nights := typicalNights(74)
	last := &nights[73]
	last.HRVLn, last.HRP10, last.SleepH = f64(math.Log(30)), f64(58), f64(4.5)
	d := lastDay(t, nights)
	if d.Score == nil || *d.Score != 0 || d.Zone != "red" {
		t.Fatalf("%+v", d)
	}
	for name, c := range d.Components {
		if c.Z >= 0 {
			t.Errorf("%s: z %v, want below 0", name, c.Z)
		}
		if c.Z < -zClip {
			t.Errorf("%s: z %v not clipped", name, c.Z)
		}
	}
}

func TestRecoveryGoodNightAndSleepCap(t *testing.T) {
	nights := typicalNights(74)
	last := &nights[73]
	last.HRVLn, last.HRP10, last.SleepH = f64(math.Log(62)), f64(47.5), f64(11)
	d := lastDay(t, nights)
	if d.Score == nil || *d.Score < 80 || d.Zone != "green" {
		t.Fatalf("%+v", d)
	}
	if c := d.Components["sleep"]; c.Z != 1 {
		t.Errorf("11 h of sleep: z %v, want the cap of 1", c.Z)
	}
}

func TestRecoveryZones(t *testing.T) {
	for score, zone := range map[int]string{100: "green", 40: "green", 39: "amber", 20: "amber", 19: "red", 0: "red"} {
		if got := recoveryZone(score); got != zone {
			t.Errorf("%d: %s, want %s", score, got, zone)
		}
	}
}

func TestRecoveryFlagsCapGreen(t *testing.T) {
	nights := typicalNights(74)
	nights[73].WristC = f64(35.7)
	d := lastDay(t, nights)
	if d.Score == nil || *d.Score < zoneGreenFrom || d.Zone != "amber" || !slices.Equal(d.Flags, []string{"temperature"}) {
		t.Fatalf("temperature: %+v", d)
	}
	nights = typicalNights(74)
	nights[73].Resp = f64(17)
	if d := lastDay(t, nights); !slices.Equal(d.Flags, []string{"respiratory_rate"}) || d.Zone == "green" {
		t.Fatalf("respiratory rate: %+v", d)
	}
	// A red day stays red.
	nights[73].HRVLn, nights[73].HRP10, nights[73].SleepH = f64(math.Log(30)), f64(58), f64(4.5)
	if d := lastDay(t, nights); d.Zone != "red" {
		t.Fatalf("red with a flag: %+v", d)
	}
}

func TestRecoveryMissingData(t *testing.T) {
	// No watch last night: no sleep, no sleeping HR, no HRV; the resting HR alone is not enough.
	nights := typicalNights(74)
	nights[73] = NightInputs{Night: nights[73].Night, RHR: f64(55)}
	d := lastDay(t, nights)
	if d.Score != nil || d.Zone != "" || !slices.Equal(d.Missing, []string{"hrv", "sleep"}) {
		t.Fatalf("no watch: %+v", d)
	}
	// Sleep from another app, no sleeping HR: the resting HR stands in.
	nights[73] = NightInputs{Night: nights[73].Night, SleepH: f64(7), RHR: f64(53), HRVN: 3, HRVLn: f64(math.Log(50))}
	d = lastDay(t, nights)
	if d.Score == nil || d.Components["hr"].Source != "resting" || d.Components["hr"].Z <= 0 {
		t.Fatalf("resting fallback: %+v %+v", d, d.Components["hr"])
	}
	// One HRV reading and 10 HR samples are too few.
	nights[73] = typicalNights(74)[73]
	nights[73].HRVN, nights[73].HRN, nights[73].RHR = 1, 10, nil
	d = lastDay(t, nights)
	if d.Score != nil || !slices.Equal(d.Missing, []string{"hrv", "hr"}) {
		t.Fatalf("too few readings: %+v", d)
	}
	// A 90-minute nap is not a night.
	nights[73] = typicalNights(74)[73]
	nights[73].SleepH = f64(1.5)
	if d = lastDay(t, nights); d.Score == nil || !slices.Equal(d.Missing, []string{"sleep"}) {
		t.Fatalf("nap: %+v", d)
	}
}

func TestRecoveryCalibrating(t *testing.T) {
	// 10 nights: no baseline yet, every day unscored.
	for _, d := range ComputeRecovery(typicalNights(10), 5) {
		if d.Score != nil || !slices.Contains(d.Missing, "baseline") {
			t.Fatalf("%+v", d)
		}
	}
	// 16 nights: the last two have 14 and 15 nights of baseline.
	days := ComputeRecovery(typicalNights(16), 5)
	for i, d := range days {
		if scored := d.Score != nil; scored != (i >= 3) {
			t.Errorf("day %d (%s): scored %v %+v", i, d.Date, scored, d)
		}
	}
}

// --- the endpoint and its SQL, end to end

// recoveryFixture uploads 36 synthetic nights (Jan 1 to Feb 5, 2026, Toronto, UTC-5) and
// serves them. Feb 3 has no data, Feb 4 a raised wrist temperature, Feb 5 a bad night.
func recoveryFixture(t *testing.T) (*httptest.Server, *Server, string) {
	t.Helper()
	duckdb := duckdbPath(t)
	dir := t.TempDir()
	store, err := OpenStore(dir)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { store.Close() })
	devices, _ := OpenDevices(filepath.Join(dir, "devices.json"))
	db, err := NewDuckDB(duckdb, dir, 30*time.Second, 1000, "256MB", 1, 2)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Date(2026, 2, 5, 15, 0, 0, 0, time.UTC)
	s := &Server{Archive: store, AdminKey: NewAdminKey(testToken), MaxBodyBytes: 4 << 20, Devices: devices, Codes: NewCodes(),
		Query: &queryAPI{db: db, now: func() time.Time { return now }}}
	ts := httptest.NewServer(s.Handler())
	t.Cleanup(ts.Close)
	upload, _, _ := devices.Add("iPhone", "")

	loc, _ := time.LoadLocation("America/Toronto")
	at := func(d time.Time, hh, mm int) string {
		return time.Date(d.Year(), d.Month(), d.Day(), hh, mm, 0, 0, loc).UTC().Format(time.RFC3339)
	}
	q := func(typ, start, end string, v float64, unit, src string) string {
		kind := "quantity"
		if strings.HasPrefix(typ, "HKCategory") {
			kind = "category"
		}
		return fixtureSample(typ, kind, start, end, v, unit, src)
	}
	var samples []string
	first := time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)
	for i := 0; i < 36; i++ {
		wake := first.AddDate(0, 0, i)
		prev := wake.AddDate(0, 0, -1)
		hrv, hr, temp := 50+8*math.Sin(float64(i)*1.3), 50+2*math.Sin(float64(i)*0.7+1), 35+0.1*math.Sin(float64(i)*0.9)
		bedH, bedM := 23, 0
		switch wake.Format("01-02") {
		case "02-03":
			continue
		case "02-04":
			hrv, hr, temp = 58, 48, 36
		case "02-05":
			hrv, hr, bedH, bedM = 25, 60, 2, 0 // to bed at 2:00: 4.5 h
		}
		bed := at(prev, bedH, bedM)
		if bedH < 12 {
			bed = at(wake, bedH, bedM)
		}
		// Core then deep sleep, from the watch; the phone's "in bed" adds nothing.
		samples = append(samples,
			q(sleepType, bed, at(wake, 3, 0), 3, "", watchSrc),
			q(sleepType, at(wake, 3, 0), at(wake, 6, 30), 4, "", watchSrc),
			q(sleepType, at(prev, 22, 30), at(wake, 7, 0), 0, "", phoneSrc))
		start, _ := time.Parse(time.RFC3339, bed)
		end, _ := time.Parse(time.RFC3339, at(wake, 6, 30))
		for ts := start.Add(5 * time.Minute); ts.Before(end); ts = ts.Add(10 * time.Minute) {
			v := ts.Format(time.RFC3339)
			samples = append(samples, q(hrType, v, v, hr, "count/min", watchSrc))
		}
		for _, h := range []string{at(prev, 18, 0), at(wake, 3, 30), at(wake, 5, 0)} {
			samples = append(samples, q(typeHRV, h, h, hrv, "ms", watchSrc))
		}
		samples = append(samples,
			q(typeRHR, at(wake, 0, 0), at(wake, 23, 59), 55, "count/min", watchSrc),
			q(typeWristT, bed, at(wake, 6, 30), temp, "degC", watchSrc),
			q(typeRespRate, at(wake, 4, 0), at(wake, 4, 0), 14, "count/min", watchSrc))
	}
	for i := 0; i < len(samples); i += 400 {
		batch := samples[i:min(i+400, len(samples))]
		mustPost(t, ts.URL, upload, `{"version":2,"samples":[`+strings.Join(batch, ",")+`],"records":[],"deletions":[]}`)
	}
	if _, err := store.Flush(context.Background(), true); err != nil {
		t.Fatal(err)
	}
	return ts, s, upload
}

func TestRecoveryEndpoint(t *testing.T) {
	ts, s, upload := recoveryFixture(t)
	read, _, _ := s.Devices.AddScoped("grafana", "", ScopeRead)
	path := "/v1/recovery?tz=" + url.QueryEscape("America/Toronto")

	// The nights as the query sees them.
	loc, _ := time.LoadLocation("America/Toronto")
	var nights []NightInputs
	err := s.Query.db.Query(context.Background(), recoverySQL(loc, time.Date(2026, 1, 30, 0, 0, 0, 0, time.UTC), time.Date(2026, 2, 5, 0, 0, 0, 0, time.UTC)),
		func(row json.RawMessage) error {
			var x NightInputs
			if err := json.Unmarshal(row, &x); err != nil {
				return err
			}
			nights = append(nights, x)
			return nil
		})
	if err != nil {
		t.Fatal(err)
	}
	if len(nights) != 7 || nights[0].Night != "2026-01-30" || nights[6].Night != "2026-02-05" {
		t.Fatalf("%d nights: %+v", len(nights), nights)
	}
	n := nights[0] // 23:00 to 6:30 of Jan 30
	if !near(n.SleepH, 7.5) || n.HRN != 45 || n.HRVN != 3 || n.RHR == nil || *n.RHR != 55 || n.WristC == nil || n.Resp == nil {
		t.Errorf("Jan 30: %+v sleep %v", n, *n.SleepH)
	}
	if want := math.Log(50 + 8*math.Sin(29*1.3)); n.HRVLn == nil || math.Abs(*n.HRVLn-want) > 1e-9 {
		t.Errorf("Jan 30 HRV %v, want %v", n.HRVLn, want)
	}
	if n := nights[4]; n.SleepH != nil || n.HRVN != 0 || n.HRN != 0 {
		t.Errorf("Feb 3 has no data: %+v", n)
	}
	if n := nights[6]; !near(n.SleepH, 4.5) || n.HRP10 == nil || *n.HRP10 != 60 {
		t.Errorf("Feb 5: %+v", n)
	}

	// The endpoint, with the iPhone's upload token.
	resp, body := call(t, http.MethodGet, ts.URL+path, upload, nil)
	if resp.StatusCode != 200 {
		t.Fatalf("%d %s", resp.StatusCode, body)
	}
	var r RecoveryResponse
	if err := json.Unmarshal(body, &r); err != nil {
		t.Fatal(err)
	}
	if r.TZ != "America/Toronto" || len(r.Days) != 5 || r.Days[0].Date != "2026-02-01" || r.Days[4].Date != "2026-02-05" ||
		r.Zones.Green != 40 || r.Zones.Amber != 20 || r.Method == "" {
		t.Fatalf("%s", body)
	}
	feb3, feb4, feb5 := r.Days[2], r.Days[3], r.Days[4]
	if feb3.Score != nil || !slices.Equal(feb3.Missing, []string{"hrv", "hr", "sleep"}) {
		t.Errorf("Feb 3: %+v", feb3)
	}
	if feb4.Score == nil || *feb4.Score < 40 || feb4.Zone != "amber" || !slices.Equal(feb4.Flags, []string{"temperature"}) {
		t.Errorf("Feb 4: %+v", feb4)
	}
	if feb5.Score == nil || feb5.Zone != "red" || feb5.Components["hr"].Source != "sleep" {
		t.Errorf("Feb 5: %+v", feb5)
	}
	for _, d := range r.Days[:2] {
		if d.Score == nil || d.Zone == "" {
			t.Errorf("%s: %+v", d.Date, d)
		}
	}

	// Read and admin tokens too; none, a bad zone or day count, no.
	for _, c := range []struct {
		token, path string
		code        int
	}{
		{read, path, 200}, {testToken, path + "&days=14", 200}, {"", path, 401}, {"nope", path, 401},
		{read, "/v1/recovery?tz=Mars/Base", 400}, {read, path + "&days=0", 400}, {read, path + "&days=15", 400},
	} {
		if resp, body := call(t, http.MethodGet, ts.URL+c.path, c.token, nil); resp.StatusCode != c.code {
			t.Errorf("%s with %q: %d, want %d: %s", c.path, c.token, resp.StatusCode, c.code, body)
		}
	}
	// The default is UTC; 14 days asked for, 14 returned.
	_, body = call(t, http.MethodGet, ts.URL+"/v1/recovery?days=14", read, nil)
	json.Unmarshal(body, &r)
	if r.TZ != "UTC" || len(r.Days) != 14 {
		t.Errorf("UTC, 14 days: %s %d", r.TZ, len(r.Days))
	}
}

func TestRecoveryCached(t *testing.T) {
	ts, s, upload := recoveryFixture(t)
	path := ts.URL + "/v1/recovery?tz=America/Toronto"
	_, first := call(t, http.MethodGet, path, upload, nil)
	// A query that would fail: the cached answer is served without running it.
	s.Query.db.Path = "/nonexistent/duckdb"
	resp, second := call(t, http.MethodGet, path, upload, nil)
	if resp.StatusCode != 200 || string(first) != string(second) {
		t.Fatalf("%d: %s", resp.StatusCode, second)
	}
	// Another zone is another entry.
	if resp, _ := call(t, http.MethodGet, ts.URL+"/v1/recovery?tz=Europe/Paris", upload, nil); resp.StatusCode != 500 {
		t.Errorf("uncached zone: %d", resp.StatusCode)
	}
}

// Without the query API there is no route: an older or query-less server answers 404 and the
// widget shows the sync status alone.
func TestRecoveryWithoutQueryAPI(t *testing.T) {
	s := testServer(t)
	upload, _, _ := s.Devices.Add("iPhone", "")
	r := httptest.NewRequest("GET", "/v1/recovery", nil)
	r.Header.Set("Authorization", "Bearer "+upload)
	w := httptest.NewRecorder()
	s.Handler().ServeHTTP(w, r)
	if w.Code != 404 {
		t.Fatalf("%d", w.Code)
	}
}

func TestRecoverySQLOnlyServerValues(t *testing.T) {
	loc, _ := time.LoadLocation("America/Toronto")
	sql := recoverySQL(loc, time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC), time.Date(2026, 1, 5, 0, 0, 0, 0, time.UTC))
	for _, want := range []string{"'America/Toronto'", "DATE '2026-01-01'", "DATE '2026-01-05'", "month BETWEEN '2025-12' AND '2026-01'"} {
		if !strings.Contains(sql, want) {
			t.Errorf("no %s in\n%s", want, sql)
		}
	}
	if strings.Contains(sql, "%!") {
		t.Errorf("format error in\n%s", sql)
	}
}
