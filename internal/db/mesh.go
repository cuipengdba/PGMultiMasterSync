package db

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"os"
	"os/exec"
	"regexp"
)

// Read the embedded templates by fixed names only. The wire never carries SQL.
func script(name string) ([]byte, error) {
	if name == "archive_info" {
		name = "hello"
	}
	b, err := queries.ReadFile("sql/" + name + ".sql")
	if err != nil {
		return nil, err
	}
	for _, part := range []string{"mesh", "version", "migration", "isolation", "shadow", "advance", "seal", "authorize", "apply", "decision", "bootstrap", "receipts", "check_history", "controller", "witness", "empty", "review_pending"} {
		marker := []byte("-- include " + part + ".sql")
		if bytes.Contains(b, marker) {
			src, e := queries.ReadFile("sql/" + part + ".sql")
			if e != nil {
				return nil, e
			}
			b = bytes.ReplaceAll(b, marker, src)
		}
	}
	return b, nil
}

var controlID = regexp.MustCompile(`^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}/[1-9][0-9]{0,7}$`)

const sessionSettings = `SET LOCAL search_path=pg_catalog,pg_temp;
SET LOCAL lock_timeout='5s';
SET LOCAL TimeZone='UTC';
SET LOCAL DateStyle='ISO, YMD';
SET LOCAL bytea_output='hex';
SET LOCAL row_security=off;
SET LOCAL client_min_messages=warning;
SET LOCAL pgmms.client='7';
`

// copyInput keeps the payload out of SQL literals and command-line arguments.
func copyInput(w io.Writer, input []byte) error {
	if _, err := io.WriteString(w, "CREATE TEMP TABLE pgmms_input (data text) ON COMMIT DROP;\nCOPY pg_temp.pgmms_input FROM STDIN;\n"); err != nil {
		return err
	}
	enc := base64.NewEncoder(base64.StdEncoding, w)
	if _, err := enc.Write(input); err != nil {
		return err
	}
	if err := enc.Close(); err != nil {
		return err
	}
	_, err := io.WriteString(w, "\n\\.\nCREATE FUNCTION pg_temp.input() RETURNS jsonb LANGUAGE sql STABLE AS $$ SELECT convert_from(decode(data,'base64'),'UTF8')::jsonb FROM pg_temp.pgmms_input $$;\n")
	return err
}

// Also protect groups installed before the subscription check. Disabled
// subscriptions retain their mappings and can resume without another refresh.
const checkReplication = `    IF EXISTS (SELECT FROM pg_extension WHERE extname='pgactive') THEN
        RAISE EXCEPTION 'business database contains pgactive';
    END IF;
    IF EXISTS (SELECT FROM pgmms.tables t JOIN pg_subscription_rel s ON s.srrelid=t.relid) THEN
        RAISE EXCEPTION 'registered table is a logical subscription target';
    END IF;
`

func guardExchange(sql *bytes.Buffer, action string) error {
	switch action {
	case "invite", "snapshot", "baseline", "before", "prove", "hello", "export", "receive", "conflicts", "resolve", "archive_info", "archive", "missing", "rescue", "rebuild", "restore", "migrate", "changes", "upgrade":
		// Refuse old handlers before redeeming an invitation or moving data.
		sql.WriteString("SELECT barrier, edits FROM pgmms.versions,pgmms.receipts LIMIT 0;\n")
		if action != "conflicts" {
			control := os.Getenv("PGMMS_CONTROL")
			if control != "" && !controlID.MatchString(control) {
				return errors.New("invalid controller identity")
			}
			// Fixed action names and a strictly validated UUID/generation only.
			fmt.Fprintf(sql, "DO $$ BEGIN\n    PERFORM pgmms.authorize('%s','%s');\n", action, control)
			sql.WriteString(checkReplication + "END $$;\n")
		}
	}
	return nil
}

func exchange(ctx context.Context, database, action string, input []byte) (json.RawMessage, error) {
	src, err := script(action)
	if err != nil {
		return nil, err
	}
	bind := action == "pull" || action == "hello" || action == "archive_info"
	var sql, stdout bytes.Buffer
	if action == "snapshot" || action == "baseline" || action == "before" || action == "prove" {
		sql.WriteString("BEGIN ISOLATION LEVEL REPEATABLE READ;\n")
	} else if bind || action == "empty" || action == "join_scope" {
		sql.WriteString("BEGIN READ ONLY;\n")
	} else {
		sql.WriteString("BEGIN;\n")
	}
	delivery := action == "export" || action == "receive"
	if delivery {
		// The final check needs a fresh catalog snapshot even if this service
		// defaults to repeatable read. Only this delivery transaction changes.
		sql.WriteString("SET TRANSACTION ISOLATION LEVEL READ COMMITTED;\n")
	}
	sql.WriteString(sessionSettings)
	if err := guardExchange(&sql, action); err != nil {
		return nil, err
	}
	if bind {
		// Read-only inventories and relay polls take a single bound parameter.
		if input == nil {
			input = []byte("{}")
		}
		sql.Write(src)
		sql.WriteString("\n\\bind '")
		sql.WriteString(base64.StdEncoding.EncodeToString(input))
		sql.WriteString("'\n\\g\n")
	} else if input != nil {
		if err = copyInput(&sql, input); err != nil {
			return nil, err
		}
	}
	if !bind {
		sql.Write(src)
	}
	if delivery {
		// A refresh can commit during COPY, sealing or apply. Keep the result
		// buffered until this separate statement and the commit both succeed.
		sql.WriteString("\nDO $delivery$ BEGIN\n" + checkReplication + "END $delivery$;\n")
	}
	sql.WriteString("\nCOMMIT;\n")
	cmd := exec.CommandContext(ctx, "psql", arguments(Request{Database: database})...)
	cmd.Stdin = &sql
	cmd.Stdout = &stdout
	// Error detail may include key values or a line of COPY data.
	if err = cmd.Run(); err != nil {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		if connectionFailed(err) {
			return nil, errConnection
		}
		return nil, fmt.Errorf("%s on %s failed, check connection, membership, invitation and supported schema", action, database)
	}
	data := bytes.TrimSpace(stdout.Bytes())
	if !json.Valid(data) {
		return nil, fmt.Errorf("invalid %s response", action)
	}
	return data, nil
}

func Invite(ctx context.Context, database string) (string, error) {
	raw, err := exchange(ctx, database, "invite", nil)
	if err != nil {
		return "", err
	}
	var token string
	if err = json.Unmarshal(raw, &token); err != nil || len(token) != 64 {
		return "", errors.New("invalid invitation response")
	}
	return token, nil
}

type hello struct {
	Node, Group, Manifest, Coordinator string
	Retired, Retirement                string
	Received                           map[string]int64
	History                            map[string]string
	Active                             map[string]bool
	Through                            int64
	Pending                            *bool
	Contiguous                         bool
	Revision                           int
	Blocked                            int
	Invalid                            int
	Resume                             bool
	Unresolved                         int
	restored, fetched, rebuilt         int
}

// Validate membership even if there is no payload to send. The founder
// must still introduce new peers before two existing members talk to them.
func (h hello) idleFor(target hello) bool {
	if target.Resume || h.Pending == nil || *h.Pending || h.Through != target.Received[h.Node] {
		return false
	}
	if h.Node == h.Coordinator {
		for id := range h.Active {
			if !target.Active[id] {
				return false
			}
		}
	}
	return true
}

type delivery struct {
	unresolved     int
	Path           string `json:"path,omitempty"`
	Source         string `json:"source"`
	Target         string `json:"target"`
	Transactions   int64  `json:"transactions"`
	RelayPolls     int    `json:"relay_polls,omitempty"`
	PublishRetries int    `json:"publish_retries,omitempty"`
	Archived       int64  `json:"archived,omitempty"`
}
type Result struct {
	OK         bool       `json:"ok"`
	Restored   int        `json:"restored,omitempty"`
	FromPeer   int        `json:"from_peer,omitempty"`
	FromOutbox int        `json:"from_outbox,omitempty"`
	Blocked    int        `json:"blocked_tables,omitempty"`
	Invalid    int        `json:"unrepresentable,omitempty"`
	Links      []delivery `json:"links"`
	Unresolved int        `json:"unresolved"`
}

func inventory(ctx context.Context, database, action string, limits []byte) (hello, error) {
	data, err := exchange(ctx, database, action, limits)
	if err != nil {
		return hello{}, err
	}
	var h hello
	if json.Unmarshal(data, &h) != nil || h.Group == "" || h.Node == "" || h.Manifest == "" {
		return h, errors.New("invalid peer identity")
	}
	if h.Through < 0 || h.Pending == nil || h.Received == nil {
		return h, errHistory
	}
	if !h.Active[h.Node] || !h.Active[h.Coordinator] {
		return h, errors.New("inactive node or coordinator")
	}
	if h.Contiguous && !h.hasDigests() {
		return h, errHistory
	}
	return h, nil
}

func inspect(ctx context.Context, database string, store *packetStore, action, peer string) (hello, error) {
	h, err := inventory(ctx, database, action, nil)
	if err != nil {
		return h, err
	}
	if !h.Contiguous {
		if store == nil && peer == "" {
			return h, errHistory
		}
		plan, err := store.restore(ctx, database, peer, h)
		if err != nil {
			return h, err
		}
		fresh, err := inspect(ctx, database, nil, action, "")
		if err != nil {
			return h, err
		}
		if fresh.Group != h.Group || fresh.Node != h.Node || fresh.Manifest != h.Manifest {
			return h, errHistory
		}
		fresh.restored, fresh.fetched, fresh.rebuilt = len(plan.bodies), plan.fetched, plan.rebuilt
		return fresh, nil
	}
	return h, nil
}

func deliver(ctx context.Context, from, to string, source, target hello, pair RelayPair, store *packetStore) (delivery, error) {
	d := delivery{Source: source.Node, Target: target.Node, unresolved: target.Unresolved}
	if source.Node == target.Node || source.Group != target.Group || source.Manifest != target.Manifest || source.Coordinator != target.Coordinator || !source.Active[target.Node] || !target.Active[source.Node] {
		return d, errors.New("peer identity, group or schema mismatch")
	}
	start := target.Received[source.Node]
	if start > source.Through {
		return d, errRegressed
	}
	if source.idleFor(target) {
		return d, nil
	}
	high := int64(-1)
	for {
		request, _ := json.Marshal(map[string]any{"node": target.Node, "group": target.Group, "manifest": target.Manifest, "received": map[string]int64{source.Node: start}})
		data, err := exchange(ctx, from, "export", request)
		if err != nil {
			return d, err
		}
		var block struct {
			Node    string
			Through int64
			Packets []json.RawMessage
			Members []json.RawMessage
		}
		if err = json.Unmarshal(data, &block); err != nil || block.Node != source.Node || block.Through < start {
			return d, errors.New("invalid sender or regressed history")
		}
		if high < 0 {
			high = block.Through
		}
		if len(block.Packets) == 0 {
			if start < high {
				return d, errors.New("required history is missing")
			}
			if len(block.Members) == 0 && !target.Resume {
				return d, nil
			}
		}
		if len(block.Packets) > 0 {
			if store != nil {
				if err := store.save(ctx, block.Packets, source.Group, source.Node, start); err != nil {
					return d, err
				}
				d.Archived += int64(len(block.Packets))
			}
			var path string
			data, path, err = d.route(ctx, pair, data)
			if err != nil {
				return d, err
			}
			// A later successful page must not hide an earlier fallback from
			// the controller's cutover check.
			if d.Path == "" || d.Path == "pgactive" {
				d.Path = path
			}
		}
		receipt, err := exchange(ctx, to, "receive", data)
		if err != nil {
			return d, err
		}
		var ack struct {
			Received   int64
			Unresolved *int
		}
		if err = json.Unmarshal(receipt, &ack); err != nil || ack.Received < start+int64(len(block.Packets)) || ack.Unresolved == nil || *ack.Unresolved < 0 {
			return d, errors.New("incomplete receipt")
		}
		d.unresolved = *ack.Unresolved
		d.Transactions += int64(len(block.Packets))
		// A concurrent worker may already have delivered later pages.
		// This receipt only verifies the prefix and packets we sent.
		// Check every remaining page up to our original export limit.
		start += int64(len(block.Packets))
		if start >= high {
			return d, nil
		}
	}
}

// A different worker can seal and deliver between two inventories. Only a
// fresh read of the same sender can confirm the receiver's newer position.
// Do not repair history, adopt a new identity, or trust the receiver alone.
func refreshIfBehind(ctx context.Context, database string, source, target hello) (hello, error) {
	required := target.Received[source.Node]
	if required <= source.Through {
		return source, nil
	}
	fresh, err := inspect(ctx, database, nil, "hello", "")
	if err != nil {
		return hello{}, err
	}
	if !source.acceptsRefresh(fresh, required) {
		return hello{}, errRegressed
	}
	return fresh, nil
}

func (h hello) acceptsRefresh(fresh hello, required int64) bool {
	if fresh.Node != h.Node || fresh.Group != h.Group || fresh.Coordinator != h.Coordinator ||
		fresh.Retired != h.Retired || fresh.Retirement != h.Retirement ||
		fresh.Manifest != h.Manifest || fresh.Revision != h.Revision || fresh.Through < required || !fresh.Contiguous {
		return false
	}
	if id := h.Retired; id != "" && (fresh.position(id) != h.position(id) ||
		fresh.History[id] != h.History[id] || !maps.Equal(fresh.Active, h.Active)) {
		return false
	}
	for origin, position := range h.Received {
		if fresh.Received[origin] < position {
			return false
		}
	}
	return true
}

// If both inventories end at the same batch, their full digests suffice.
// Otherwise request all shorter, nonempty prefixes in one read on the
// longer side. Include third-party origins shared by this pair.
func checkPrefixes(ctx context.Context, database string, h, peer hello) error {
	limits := make(map[string]int64)
	for origin, digest := range h.History {
		other := peer.position(origin)
		if other == 0 {
			continue
		}
		switch n := h.position(origin); {
		case n == other && digest != peer.History[origin]:
			return errDiverged
		case n > other:
			limits[origin] = other
		}
	}
	if len(limits) == 0 {
		return nil
	}
	req, err := json.Marshal(limits)
	if err != nil {
		return err
	}
	fresh, err := inventory(ctx, database, "hello", req)
	if err != nil {
		return err
	}
	if !h.acceptsRefresh(fresh, h.Through) {
		return errRegressed
	}
	for origin := range limits {
		if fresh.History[origin] != peer.History[origin] {
			return errDiverged
		}
	}
	return nil
}

func (h hello) position(origin string) int64 {
	if origin == h.Node {
		return h.Through
	}
	return h.Received[origin]
}

func (h hello) hasDigests() bool {
	if h.History == nil || h.Through > 0 && len(h.History[h.Node]) != 64 {
		return false
	}
	for origin, through := range h.Received {
		if origin == h.Node || through <= 0 || len(h.History[origin]) != 64 {
			return false
		}
	}
	for origin := range h.History {
		if h.position(origin) <= 0 {
			return false
		}
	}
	return true
}

// Verify both directions before the first export, including idle rounds
// and schema catch-up. A restored origin may have reused a batch number.
func verifyPair(ctx context.Context, left, right string, a, b hello) (hello, hello, error) {
	if a.Group != b.Group || a.Coordinator != b.Coordinator || a.Node == b.Node {
		return a, b, errors.New("peer identity or group mismatch")
	}
	// After an explicit retirement the third origin cannot supply a later
	// batch. A shorter prefix on one survivor is a loss of evidence, even
	// when its last receipt disappeared with the packet. Never seal new
	// writes or attempt ordinary backlog recovery on that basis.
	if a.Retired != b.Retired || a.Retirement != b.Retirement || (a.Retired == "") != (a.Retirement == "") {
		return a, b, errRetirement
	}
	if id := a.Retired; id != "" {
		if len(a.Active) != 2 || a.Active[id] || !maps.Equal(a.Active, b.Active) {
			return a, b, errRetirement
		}
		if a.position(id) != b.position(id) {
			return a, b, errRetiredHistory
		}
	}
	a, err := refreshIfBehind(ctx, left, a, b)
	if err != nil {
		return a, b, err
	}
	b, err = refreshIfBehind(ctx, right, b, a)
	if err != nil {
		return a, b, err
	}
	if err = checkPrefixes(ctx, left, a, b); err != nil {
		return a, b, err
	}
	return a, b, checkPrefixes(ctx, right, b, a)
}

func Sync(ctx context.Context, left, right string) (Result, error) {
	return SyncVia(ctx, left, right, RelayPair{})
}

func SyncVia(ctx context.Context, left, right string, pair RelayPair) (Result, error) {
	var result Result
	var store *packetStore
	if path, configured := os.LookupEnv("PGMMS_ARCHIVE"); configured {
		var err error
		store, err = openStore(path)
		if err != nil {
			return result, err
		}
		defer store.Close()
	}
	a, err := inspect(ctx, left, store, "hello", right)
	if err != nil {
		return result, err
	}
	b, err := inspect(ctx, right, store, "hello", left)
	if err != nil {
		return result, err
	}
	result.Restored = a.restored + b.restored
	result.FromPeer = a.fetched + b.fetched
	result.FromOutbox = a.rebuilt + b.rebuilt
	a, b, err = verifyPair(ctx, left, right, a, b)
	if err != nil {
		return result, err
	}
	if a.Manifest != b.Manifest {
		if a.Revision > b.Revision {
			b, err = catchUp(ctx, left, right, a, b)
		} else {
			a, err = catchUp(ctx, right, left, b, a)
		}
		if err != nil {
			return result, err
		}
		// An upgrade can seal outstanding transactions at the old revision.
		a, b, err = verifyPair(ctx, left, right, a, b)
		if err != nil {
			return result, err
		}
	}
	forward, err := deliver(ctx, left, right, a, b, pair, store)
	if err != nil {
		return result, err
	}
	reverse, err := deliver(ctx, right, left, b, a, RelayPair{pair.Receiver, pair.Sender}, store)
	if err != nil {
		return result, err
	}
	// Each receipt includes all unresolved packets at its target, not just
	// this origin. An idle direction retains its target's inspected value.
	result.Links = []delivery{forward, reverse}
	result.Unresolved = forward.unresolved + reverse.unresolved
	result.Blocked = a.Blocked + b.Blocked
	result.Invalid = a.Invalid + b.Invalid
	result.OK = result.Unresolved == 0 && result.Blocked == 0 && result.Invalid == 0
	return result, nil
}
