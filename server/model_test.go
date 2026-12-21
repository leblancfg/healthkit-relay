package main

import "testing"

// The app's states are logged by name; "extension" (app 1.0.0 (16)) marks batches the widget
// extension sent itself. Anything else is logged as "unknown".
func TestBatchAppState(t *testing.T) {
	for in, want := range map[string]string{
		"active": "active", "inactive": "inactive", "background": "background",
		"extension": "extension", "": "unknown", "foreground": "unknown",
	} {
		if got := (&Batch{AppState: in}).appState(); got != want {
			t.Errorf("appState(%q) = %q, want %q", in, got, want)
		}
	}
}
