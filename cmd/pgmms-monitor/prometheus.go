package main

import (
	"fmt"
	"strings"
)

func bit(b bool) int64 {
	if b {
		return 1
	}
	return 0
}

// The only labels are positional indices and closed diagnostic codes. Do
// not pass through service names, UUIDs, file names or database error text.
func (r report) prometheus() string {
	var buf strings.Builder
	gauge := func(name, desc string) {
		fmt.Fprintf(&buf, "# HELP pgmms_%s %s\n# TYPE pgmms_%s gauge\n", name, desc, name)
	}
	scalar := func(name, desc string, value int64) {
		gauge(name, desc)
		fmt.Fprintf(&buf, "pgmms_%s %d\n", name, value)
	}
	scalar("ok", "One when the sample is complete and has no alerts.", bit(r.OK))
	scalar("sample_timestamp_seconds", "Unix time of the completed database poll.", r.Timestamp)
	gauge("peer_readable", "One when the member returned a usable snapshot.")
	for _, p := range r.Peers {
		fmt.Fprintf(&buf, "pgmms_peer_readable{peer=\"%d\"} %d\n", p.Index, bit(p.Readable))
	}
	gauge("peer_alert", "Active diagnostic for a member.")
	for _, p := range r.Peers {
		for _, reason := range p.Alerts {
			fmt.Fprintf(&buf, "pgmms_peer_alert{peer=\"%d\",reason=\"%s\"} 1\n", p.Index, reason)
		}
	}
	for _, m := range []struct {
		name, help string
		value      func(*stats) int64
	}{
		{"generation", "Controller generation, zero for direct groups.", func(s *stats) int64 { return s.Generation }},
		{"conflicts", "Transactions in conflict.", func(s *stats) int64 { return s.Conflicts }},
		{"waiting", "Transactions waiting for replay.", func(s *stats) int64 { return s.Waiting }},
		{"schema_holds", "Transactions held for schema changes.", func(s *stats) int64 { return s.SchemaHolds }},
		{"conversion_holds", "Transactions held for conversion.", func(s *stats) int64 { return s.ConversionHolds }},
		{"unrepresentable", "Values that failed a staged conversion.", func(s *stats) int64 { return s.Unrepresentable }},
		{"missing_packets", "Local receipts missing packet bodies.", func(s *stats) int64 { return s.Missing }},
		{"unsealed_transactions", "Committed transactions not yet sealed.", func(s *stats) int64 { return s.Unsealed }},
		{"oldest_unsealed_seconds", "Age since capture of the oldest unsealed event.", func(s *stats) int64 { return s.OldestSeconds }},
		{"metadata_bytes", "Space occupied by pgmms tables including indexes and TOAST.", func(s *stats) int64 { return s.StorageBytes }},
		{"outbox_events", "All retained local events, including sealed events.", func(s *stats) int64 { return s.Events }},
	} {
		gauge(m.name, m.help)
		for _, p := range r.Peers {
			if p.Stats != nil {
				fmt.Fprintf(&buf, "pgmms_%s{peer=\"%d\"} %d\n", m.name, p.Index, m.value(p.Stats))
			}
		}
	}
	// A pre-upgrade database has no ordered receipt IDs. Omit the gauge
	// when the sample cannot establish an invalid packet count.
	gauge("invalid_packets", "Stored packets failing local integrity checks.")
	for _, p := range r.Peers {
		if p.Stats != nil && p.Stats.Invalid != nil {
			fmt.Fprintf(&buf, "pgmms_invalid_packets{peer=\"%d\"} %d\n", p.Index, *p.Stats.Invalid)
		}
	}
	gauge("direction_state", "State of each observed source and target pair.")
	for _, d := range r.Directions {
		fmt.Fprintf(&buf, "pgmms_direction_state{source=\"%d\",target=\"%d\",state=\"%s\"} 1\n", d.Source, d.Target, d.State)
	}
	gauge("missing_deliveries", "Sealed transactions not received by this target, if known.")
	for _, d := range r.Directions {
		if d.Behind != nil {
			fmt.Fprintf(&buf, "pgmms_missing_deliveries{source=\"%d\",target=\"%d\"} %d\n", d.Source, d.Target, *d.Behind)
		}
	}
	gauge("archive_state", "Current archive capacity state.")
	fmt.Fprintf(&buf, "pgmms_archive_state{state=\"%s\"} 1\n", r.ArchiveState)
	if s := r.Archive; s != nil {
		gauge("archive_available_bytes", "Available bytes on the archive filesystem.")
		fmt.Fprintf(&buf, "pgmms_archive_available_bytes %d\n", s.AvailableBytes)
		gauge("archive_used_percent", "Percent of the archive filesystem unavailable for new data.")
		fmt.Fprintf(&buf, "pgmms_archive_used_percent %d\n", s.UsedPercent)
		if i := s.Inodes; i != nil {
			gauge("archive_available_inodes", "Available inodes on the archive filesystem.")
			fmt.Fprintf(&buf, "pgmms_archive_available_inodes %d\n", i.Available)
			gauge("archive_inode_used_percent", "Percent of archive filesystem inodes in use.")
			fmt.Fprintf(&buf, "pgmms_archive_inode_used_percent %d\n", i.UsedPercent)
		}
	}
	return buf.String()
}
