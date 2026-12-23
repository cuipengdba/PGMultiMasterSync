// Loopback-only webhook for the isolated package test. Never persist payloads.
package main

import (
	"encoding/json"
	"log"
	"net/http"
	"os"
	"sync"
	"time"
)

type notification struct {
	Status   string
	Receiver string
	Alerts   []struct {
		Status      string
		Fingerprint string
		Labels      map[string]string
	}
}

func (n notification) kind() string {
	if n.Receiver != "local" || len(n.Alerts) != 1 || n.Status != n.Alerts[0].Status {
		return ""
	}
	a := n.Alerts[0]
	if a.Fingerprint == "" || a.Labels["job"] != "pgmms" || a.Labels["instance"] != "127.0.0.1:9100" || a.Labels["severity"] != "critical" {
		return ""
	}
	switch a.Labels["alertname"] {
	case "PGMMSArchiveUnavailable":
		switch a.Labels["state"] {
		case "unavailable":
			return "archive"
		case "protected":
			return "protected"
		}
	case "PGMMSSampleUnavailable":
		return "sample"
	}
	return ""
}

func main() {
	if err := os.Mkdir("webhook", 0700); err != nil {
		log.Fatal(err)
	}
	var mu sync.Mutex
	fingerprints := make(map[string]string)
	mux := http.NewServeMux()
	mux.HandleFunc("POST /events", func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		defer mu.Unlock()
		var n notification
		marker, fingerprint := "unexpected", ""
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 65536)).Decode(&n); err == nil {
			if kind := n.kind(); kind != "" && (n.Status == "firing" || n.Status == "resolved") {
				fingerprint = n.Alerts[0].Fingerprint
				if n.Status == "firing" && fingerprints[kind] == "" {
					fingerprints[kind] = fingerprint
				}
				if fingerprints[kind] == fingerprint {
					marker = kind + "." + n.Status
				}
			}
		}
		log.Printf("webhook marker=%s alerts=%d", marker, len(n.Alerts))
		if err := os.WriteFile("webhook/"+marker, []byte(fingerprint), 0600); err != nil {
			log.Fatal(err)
		}
		w.WriteHeader(http.StatusNoContent)
	})
	srv := &http.Server{Addr: "127.0.0.1:9181", Handler: mux, ReadTimeout: 5 * time.Second, WriteTimeout: 5 * time.Second}
	log.Fatal(srv.ListenAndServe())
}
