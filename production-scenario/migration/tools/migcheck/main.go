// migcheck drives an application-shaped write load through a live migration
// from a plain Postgres into Multigres, and checks afterwards that every write
// the application was told had committed is on both sides.
//
// The load writes to whichever endpoint the file named by -endpoint-file holds
// ("source" or "gateway"); changing the file is the application's cutover, as a
// config flip would be. Each operation is either an order insert (one row,
// returning its id from a bigserial) or a transfer between two accounts
// (two UPDATEs plus a ledger row, in one transaction).
//
//	migcheck seed   -dsn SRC -accounts 1000 -orders 3000000
//	migcheck run    -source SRC -gateway GW -endpoint-file /tmp/endpoint -run r1 -workers 8 -rate 40 -duration 10m -out dir
//	migcheck verify -dsn DSN -label target -run r1 -out dir
//	migcheck ctl    -dsn GW -script /tmp/ctl.sql -log dir/ctl.log
//
// ctl holds one gateway session open and runs each statement appended to the
// script file, because once a migration exists the gateway refuses new
// connections and only an already-open session can drive it. A line
// "\wait NAME PHASE TIMEOUT" polls multigres.stat_migration until the phase
// is reached, logging every change.
package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"math/rand"
	"os"
	"os/signal"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
)

const (
	ok        = "ok"        // commit acknowledged
	failed    = "failed"    // error before the statement was sent: definitely not written
	ambiguous = "ambiguous" // error after sending: may or may not be written
)

type event struct {
	T        int64  `json:"t"` // unix micro at completion
	Worker   int    `json:"w"`
	Seq      int64  `json:"s"`
	Kind     string `json:"k"`  // "order" or "xfer"
	Endpoint string `json:"ep"` // "source" or "gateway"
	Result   string `json:"r"`
	ID       int64  `json:"id,omitempty"` // order id returned by the server
	LatUS    int64  `json:"lat"`
	Code     string `json:"c,omitempty"` // SQLSTATE
	Err      string `json:"e,omitempty"`
}

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: migcheck seed|run|verify [flags]")
		os.Exit(2)
	}
	switch os.Args[1] {
	case "seed":
		seedCmd(os.Args[2:])
	case "run":
		runCmd(os.Args[2:])
	case "verify":
		verifyCmd(os.Args[2:])
	case "ctl":
		ctlCmd(os.Args[2:])
	default:
		fmt.Fprintln(os.Stderr, "unknown command", os.Args[1])
		os.Exit(2)
	}
}

func connect(ctx context.Context, dsn string) (*pgx.Conn, error) {
	cfg, err := pgx.ParseConfig(dsn)
	if err != nil {
		return nil, err
	}
	cfg.DefaultQueryExecMode = pgx.QueryExecModeSimpleProtocol
	cfg.ConnectTimeout = 3 * time.Second
	return pgx.ConnectConfig(ctx, cfg)
}

func die(format string, a ...any) {
	fmt.Fprintf(os.Stderr, format+"\n", a...)
	os.Exit(1)
}

// ---------------------------------------------------------------- seed

func seedCmd(args []string) {
	fs := flag.NewFlagSet("seed", flag.ExitOnError)
	dsn := fs.String("dsn", "", "source DSN (the application role, which owns the tables)")
	accounts := fs.Int("accounts", 1000, "accounts, each starting with balance 1000")
	orders := fs.Int("orders", 1000000, "seed orders to insert (sets the size of the initial copy)")
	payload := fs.Int("payload", 200, "bytes of payload per seed order")
	_ = fs.Parse(args)
	ctx := context.Background()
	c, err := connect(ctx, *dsn)
	if err != nil {
		die("connect: %v", err)
	}
	defer c.Close(ctx)
	stmts := []string{
		`CREATE TABLE IF NOT EXISTS accounts (id int PRIMARY KEY, balance bigint NOT NULL)`,
		`CREATE TABLE IF NOT EXISTS orders (
			id      bigserial PRIMARY KEY,
			run     text        NOT NULL,
			worker  int         NOT NULL,
			seq     bigint      NOT NULL,
			at      timestamptz NOT NULL DEFAULT now(),
			payload text,
			UNIQUE (run, worker, seq))`,
		`CREATE TABLE IF NOT EXISTS transfers (
			id      bigserial PRIMARY KEY,
			run     text   NOT NULL,
			worker  int    NOT NULL,
			seq     bigint NOT NULL,
			from_id int    NOT NULL,
			to_id   int    NOT NULL,
			amount  bigint NOT NULL,
			at      timestamptz NOT NULL DEFAULT now(),
			UNIQUE (run, worker, seq))`,
		fmt.Sprintf(`INSERT INTO accounts SELECT g, 1000 FROM generate_series(1, %d) g ON CONFLICT DO NOTHING`, *accounts),
	}
	for _, s := range stmts {
		if _, err := c.Exec(ctx, s); err != nil {
			die("%s: %v", strings.Fields(s)[0], err)
		}
	}
	var have int64
	_ = c.QueryRow(ctx, `SELECT count(*) FROM orders WHERE run = 'seed'`).Scan(&have)
	for done := have; done < int64(*orders); {
		n := min(int64(200000), int64(*orders)-done)
		_, err := c.Exec(ctx, fmt.Sprintf(`INSERT INTO orders (run, worker, seq, payload)
			SELECT 'seed', 0, g, repeat(md5(g::text), %d) FROM generate_series(%d, %d) g`,
			(*payload+31)/32, done+1, done+n))
		if err != nil {
			die("seed orders: %v", err)
		}
		done += n
		fmt.Printf("seeded %d orders\n", done)
	}
	_, _ = c.Exec(ctx, `ANALYZE`)
	fmt.Println("seed done")
}

// ---------------------------------------------------------------- run

type endpointWatch struct {
	path string
	mu   sync.Mutex
	last string
}

func (e *endpointWatch) get() string {
	b, err := os.ReadFile(e.path)
	if err != nil {
		return "source"
	}
	s := strings.TrimSpace(string(b))
	if s != "gateway" {
		s = "source"
	}
	return s
}

func runCmd(args []string) {
	fs := flag.NewFlagSet("run", flag.ExitOnError)
	src := fs.String("source", "", "DSN of the source (the application role)")
	gw := fs.String("gateway", "", "DSN of the Multigres gateway")
	epFile := fs.String("endpoint-file", "/tmp/endpoint", "file holding source|gateway; read before every operation")
	run := fs.String("run", "", "run id")
	workers := fs.Int("workers", 8, "concurrent connections")
	rate := fs.Float64("rate", 40, "operations per second per worker")
	every := fs.Int("transfer-every", 4, "every Nth operation is a transfer, the rest are order inserts")
	bystander := fs.Bool("bystander", false, "write only to table bystander, through the gateway: an application already on the target")
	accounts := fs.Int("accounts", 1000, "accounts to transfer between")
	duration := fs.Duration("duration", 10*time.Minute, "how long to run (SIGTERM stops early)")
	out := fs.String("out", "out", "output directory")
	_ = fs.Parse(args)
	if *run == "" || *src == "" || *gw == "" {
		die("-run, -source and -gateway are required")
	}
	if err := os.MkdirAll(*out, 0o755); err != nil {
		die("%v", err)
	}
	dsn := map[string]string{"source": *src, "gateway": *gw}
	ep := &endpointWatch{path: *epFile}

	ctx, cancel := context.WithTimeout(context.Background(), *duration)
	defer cancel()
	sig := make(chan os.Signal, 1)
	signal.Notify(sig, syscall.SIGTERM, syscall.SIGINT)
	go func() { <-sig; cancel() }()

	var wg sync.WaitGroup
	for w := 0; w < *workers; w++ {
		wg.Add(1)
		go func(w int) {
			defer wg.Done()
			worker(ctx, w, *run, dsn, ep, *rate, *every, *accounts, *out, *bystander)
		}(w)
	}
	wg.Wait()
	fmt.Println("run done")
}

func classify(err error) (string, string) {
	var pe *pgconn.PgError
	if errors.As(err, &pe) {
		// The server answered with an error. A session terminated or refused
		// mid-transaction (class 57, 08) may have raced its own COMMIT, so
		// count it as ambiguous; any other error means it did not commit.
		if strings.HasPrefix(pe.Code, "57") || strings.HasPrefix(pe.Code, "08") {
			return ambiguous, pe.Code
		}
		return failed, pe.Code
	}
	if pgconn.SafeToRetry(err) {
		return failed, ""
	}
	return ambiguous, ""
}

func worker(ctx context.Context, w int, run string, dsn map[string]string, ep *endpointWatch,
	rate float64, every, accounts int, out string, bystander bool) {
	f, err := os.Create(filepath.Join(out, fmt.Sprintf("events-%02d.jsonl", w)))
	if err != nil {
		die("%v", err)
	}
	defer f.Close()
	bw := bufio.NewWriter(f)
	defer bw.Flush()
	enc := json.NewEncoder(bw)
	rng := rand.New(rand.NewSource(int64(w) + time.Now().UnixNano()))
	interval := time.Duration(float64(time.Second) / rate)
	tick := time.NewTicker(interval)
	defer tick.Stop()

	var conn *pgx.Conn
	cur := ""
	var seq int64
	lastFlush := time.Now()
	for {
		select {
		case <-ctx.Done():
			if conn != nil {
				conn.Close(context.Background())
			}
			return
		case <-tick.C:
		}
		want := ep.get()
		if bystander {
			want = "gateway"
		}
		if conn != nil && want != cur {
			conn.Close(context.Background())
			conn = nil
		}
		seq++
		kind := "order"
		if bystander {
			kind = "bystander"
		} else if every > 0 && seq%int64(every) == 0 {
			kind = "xfer"
		}
		ev := event{Worker: w, Seq: seq, Kind: kind, Endpoint: want}
		start := time.Now()
		if conn == nil {
			cctx, ccancel := context.WithTimeout(ctx, 3*time.Second)
			conn, err = connect(cctx, dsn[want])
			ccancel()
			if err != nil {
				conn = nil
				ev.Result, ev.Err = failed, trim(err)
				var pe *pgconn.PgError
				if errors.As(err, &pe) {
					ev.Code = pe.Code
				}
				ev.T, ev.LatUS = time.Now().UnixMicro(), time.Since(start).Microseconds()
				_ = enc.Encode(ev)
				continue
			}
			cur = want
		}
		octx, ocancel := context.WithTimeout(context.Background(), 10*time.Second)
		if kind == "bystander" {
			_, err = conn.Exec(octx, `INSERT INTO bystander (run, worker, seq) VALUES ($1, $2, $3)`, run, w, seq)
		} else if kind == "order" {
			err = conn.QueryRow(octx, `INSERT INTO orders (run, worker, seq, payload) VALUES ($1, $2, $3, $4) RETURNING id`,
				run, w, seq, "live").Scan(&ev.ID)
		} else {
			a := 1 + rng.Intn(accounts)
			b := 1 + rng.Intn(accounts-1)
			if b >= a {
				b++
			}
			lo, hi := min(a, b), max(a, b)
			amt := int64(1 + rng.Intn(50))
			// Lock in id order so concurrent transfers cannot deadlock.
			err = pgx.BeginFunc(octx, conn, func(tx pgx.Tx) error {
				if _, err := tx.Exec(octx, `SELECT id FROM accounts WHERE id IN ($1, $2) ORDER BY id FOR UPDATE`, lo, hi); err != nil {
					return err
				}
				if _, err := tx.Exec(octx, `UPDATE accounts SET balance = balance - $1 WHERE id = $2`, amt, a); err != nil {
					return err
				}
				if _, err := tx.Exec(octx, `UPDATE accounts SET balance = balance + $1 WHERE id = $2`, amt, b); err != nil {
					return err
				}
				_, err := tx.Exec(octx, `INSERT INTO transfers (run, worker, seq, from_id, to_id, amount) VALUES ($1, $2, $3, $4, $5, $6)`,
					run, w, seq, a, b, amt)
				return err
			})
		}
		ocancel()
		ev.T, ev.LatUS = time.Now().UnixMicro(), time.Since(start).Microseconds()
		if err == nil {
			ev.Result = ok
		} else {
			ev.Result, ev.Code = classify(err)
			ev.Err = trim(err)
			if conn.IsClosed() || ev.Result == ambiguous || ev.Code == "57P01" || ev.Code == "57P03" || strings.HasPrefix(ev.Code, "08") {
				conn.Close(context.Background())
				conn = nil
			}
		}
		_ = enc.Encode(ev)
		if time.Since(lastFlush) > time.Second {
			_ = bw.Flush()
			lastFlush = time.Now()
		}
	}
}

func trim(err error) string {
	s := err.Error()
	if len(s) > 200 {
		s = s[:200]
	}
	return s
}

// ---------------------------------------------------------------- verify

type key struct {
	W int
	S int64
}

func loadEvents(dir string) ([]event, error) {
	files, err := filepath.Glob(filepath.Join(dir, "events-*.jsonl"))
	if err != nil {
		return nil, err
	}
	var evs []event
	for _, fn := range files {
		f, err := os.Open(fn)
		if err != nil {
			return nil, err
		}
		sc := bufio.NewScanner(f)
		sc.Buffer(make([]byte, 1<<20), 1<<20)
		for sc.Scan() {
			var e event
			if json.Unmarshal(sc.Bytes(), &e) == nil {
				evs = append(evs, e)
			}
		}
		f.Close()
	}
	sort.Slice(evs, func(i, j int) bool { return evs[i].T < evs[j].T })
	return evs, nil
}

func verifyCmd(args []string) {
	fs := flag.NewFlagSet("verify", flag.ExitOnError)
	dsn := fs.String("dsn", "", "DSN of the side to check")
	label := fs.String("label", "target", "name of the side, used in the output file name")
	run := fs.String("run", "", "run id")
	out := fs.String("out", "out", "directory holding the run's events")
	_ = fs.Parse(args)
	evs, err := loadEvents(*out)
	if err != nil || len(evs) == 0 {
		die("no events in %s: %v", *out, err)
	}
	ctx := context.Background()
	c, err := connect(ctx, *dsn)
	if err != nil {
		die("connect: %v", err)
	}
	defer c.Close(ctx)

	orders := map[key]int64{}
	rows, err := c.Query(ctx, `SELECT worker, seq, id FROM orders WHERE run = $1`, *run)
	if err != nil {
		die("orders: %v", err)
	}
	for rows.Next() {
		var k key
		var id int64
		_ = rows.Scan(&k.W, &k.S, &id)
		orders[k] = id
	}
	rows.Close()
	xfers := map[key]bool{}
	rows, err = c.Query(ctx, `SELECT worker, seq FROM transfers WHERE run = $1`, *run)
	if err != nil {
		die("transfers: %v", err)
	}
	for rows.Next() {
		var k key
		_ = rows.Scan(&k.W, &k.S)
		xfers[k] = true
	}
	rows.Close()

	var sum, n, ledgerBad int64
	_ = c.QueryRow(ctx, `SELECT coalesce(sum(balance), 0), count(*) FROM accounts`).Scan(&sum, &n)
	// Every balance must equal 1000 plus what the ledger says came in, minus what went out.
	_ = c.QueryRow(ctx, `
		WITH flow AS (
			SELECT to_id AS id, amount FROM transfers
			UNION ALL SELECT from_id, -amount FROM transfers)
		SELECT count(*) FROM accounts a
		LEFT JOIN (SELECT id, sum(amount) AS net FROM flow GROUP BY id) f USING (id)
		WHERE a.balance <> 1000 + coalesce(f.net, 0)`).Scan(&ledgerBad)
	var maxID int64
	_ = c.QueryRow(ctx, `SELECT coalesce(max(id), 0) FROM orders`).Scan(&maxID)

	type counts struct{ Acked, AckedMissing, IDMismatch, Ambiguous, AmbiguousPresent, Failed, FailedPresent int64 }
	byKind := map[string]*counts{"order": {}, "xfer": {}}
	byEP := map[string]map[string]int64{}
	codes := map[string]int64{}
	var missing []event
	for _, e := range evs {
		if e.Kind == "bystander" {
			continue
		}
		cnt := byKind[e.Kind]
		if byEP[e.Endpoint] == nil {
			byEP[e.Endpoint] = map[string]int64{}
		}
		byEP[e.Endpoint][e.Result]++
		if e.Result != ok {
			codes[e.Endpoint+" "+e.Result+" "+e.Code+" "+firstWords(e.Err)]++
		}
		k := key{e.Worker, e.Seq}
		var present bool
		var id int64
		if e.Kind == "order" {
			id, present = orders[k]
		} else {
			present = xfers[k]
		}
		switch e.Result {
		case ok:
			cnt.Acked++
			if !present {
				cnt.AckedMissing++
				missing = append(missing, e)
			} else if e.Kind == "order" && id != e.ID {
				cnt.IDMismatch++
			}
		case ambiguous:
			cnt.Ambiguous++
			if present {
				cnt.AmbiguousPresent++
			}
		default:
			cnt.Failed++
			if present {
				cnt.FailedPresent++
			}
		}
	}

	// Cutover: last acknowledged write through the source, first through the gateway.
	var lastSrc, firstGw, lastGw, firstSrcAfterGw int64
	for _, e := range evs {
		if e.Result != ok {
			continue
		}
		if e.Endpoint == "source" {
			if firstGw != 0 && firstSrcAfterGw == 0 && e.T > firstGw {
				firstSrcAfterGw = e.T
			}
			lastSrc = max(lastSrc, e.T)
		} else {
			if firstGw == 0 {
				firstGw = e.T
			}
			lastGw = e.T
		}
	}
	// Longest stretch with no acknowledged write at all.
	var gapStart, gapLen, prev int64
	for _, e := range evs {
		if e.Result != ok {
			continue
		}
		if prev != 0 && e.T-prev > gapLen {
			gapLen, gapStart = e.T-prev, prev
		}
		prev = e.T
	}

	rep := map[string]any{
		"side":                   *label,
		"run":                    *run,
		"events":                 len(evs),
		"orders":                 byKind["order"],
		"transfers":              byKind["xfer"],
		"by_endpoint":            byEP,
		"errors":                 codes,
		"accounts":               n,
		"balance_sum":            sum,
		"balance_sum_expected":   n * 1000,
		"accounts_off_ledger":    ledgerBad,
		"max_order_id":           maxID,
		"last_ack_source":        ts(lastSrc),
		"first_ack_gateway":      ts(firstGw),
		"last_ack_gateway":       ts(lastGw),
		"source_ack_after_gw":    ts(firstSrcAfterGw),
		"cutover_no_ack_seconds": secs(firstGw - lastSrc),
		"longest_no_ack_seconds": secs(gapLen),
		"longest_no_ack_from":    ts(gapStart),
	}
	b, _ := json.MarshalIndent(rep, "", "  ")
	fmt.Println(string(b))
	_ = os.WriteFile(filepath.Join(*out, "verify-"+*label+".json"), b, 0o644)
	if len(missing) > 0 {
		f, _ := os.Create(filepath.Join(*out, "missing-"+*label+".jsonl"))
		enc := json.NewEncoder(f)
		for _, e := range missing {
			_ = enc.Encode(e)
		}
		f.Close()
	}
}

func firstWords(s string) string {
	f := strings.Fields(s)
	if len(f) > 6 {
		f = f[:6]
	}
	return strings.Join(f, " ")
}

func ts(us int64) string {
	if us == 0 {
		return ""
	}
	return time.UnixMicro(us).UTC().Format("15:04:05.000")
}

func secs(us int64) float64 {
	if us <= 0 {
		return 0
	}
	return float64(us/1000) / 1000
}

// ---------------------------------------------------------------- ctl

func ctlCmd(args []string) {
	fs := flag.NewFlagSet("ctl", flag.ExitOnError)
	dsn := fs.String("dsn", "", "gateway DSN")
	script := fs.String("script", "/tmp/ctl.sql", "file to follow; one statement per line")
	logPath := fs.String("log", "ctl.log", "log file")
	_ = fs.Parse(args)
	lf, err := os.OpenFile(*logPath, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o644)
	if err != nil {
		die("%v", err)
	}
	logf := func(format string, a ...any) {
		line := time.Now().UTC().Format("15:04:05.000") + " " + fmt.Sprintf(format, a...)
		fmt.Fprintln(lf, line)
		fmt.Println(line)
	}
	ctx := context.Background()
	c, err := connect(ctx, *dsn)
	if err != nil {
		die("connect: %v", err)
	}
	logf("session open")
	f, err := os.OpenFile(*script, os.O_CREATE|os.O_RDONLY, 0o644)
	if err != nil {
		die("%v", err)
	}
	rd := bufio.NewReader(f)
	var pending string
	for {
		chunk, err := rd.ReadString('\n')
		pending += chunk
		if err != nil { // no complete line yet
			time.Sleep(200 * time.Millisecond)
			continue
		}
		line := strings.TrimSpace(pending)
		pending = ""
		if line == "" || strings.HasPrefix(line, "--") {
			continue
		}
		if strings.HasPrefix(line, `\wait `) {
			ctlWait(c, line, logf)
			continue
		}
		if line == `\quit` {
			logf("quit")
			return
		}
		logf("> %s", redact.ReplaceAllString(line, "password '***'"))
		start := time.Now()
		rows, err := c.Query(ctx, line)
		if err == nil {
			n := 0
			for rows.Next() {
				vals, _ := rows.Values()
				logf("  %v", vals)
				n++
			}
			rows.Close()
			err = rows.Err()
			if err == nil {
				logf("< ok %s (%d rows, %.3f s)", rows.CommandTag().String(), n, time.Since(start).Seconds())
			}
		}
		if err != nil {
			logf("< ERROR %.3f s: %v", time.Since(start).Seconds(), err)
			if c.IsClosed() {
				logf("session lost")
				return
			}
		}
	}
}

var redact = regexp.MustCompile(`(?i)password\s+'[^']*'`)

func ctlWait(c *pgx.Conn, line string, logf func(string, ...any)) {
	f := strings.Fields(line)
	if len(f) != 4 {
		logf("bad wait: %s", line)
		return
	}
	name, phase := f[1], f[2]
	to, err := time.ParseDuration(f[3])
	if err != nil {
		logf("bad wait timeout: %s", f[3])
		return
	}
	logf("wait %s for %s (up to %s)", name, phase, to)
	deadline := time.Now().Add(to)
	last := ""
	for time.Now().Before(deadline) {
		// The gateway answers this view itself and returns every column as text,
		// so read the values generically rather than into typed variables.
		var ph string
		cur := ""
		rows, err := c.Query(context.Background(), fmt.Sprintf(`SELECT migration_phase, active_direction, ready_relations, total_relations, lag_bytes, lag_seconds, last_error FROM multigres.stat_migration WHERE migration_name = '%s'`, name))
		if err == nil {
			var v []any
			if rows.Next() {
				v, err = rows.Values()
			}
			rows.Close()
			if err == nil {
				err = rows.Err()
			}
			if err == nil && len(v) == 7 {
				ph = fmt.Sprint(v[0])
				cur = fmt.Sprintf("phase=%v dir=%v relations=%v/%v lag_bytes=%v lag_seconds=%v err=%v", v[0], v[1], v[2], v[3], v[4], v[5], v[6])
			} else if err == nil {
				err = errors.New("migration not found")
			}
		}
		if err != nil {
			cur = "error: " + trim(err)
		}
		if cur != last {
			logf("  %s", cur)
			last = cur
		}
		if err == nil && (ph == phase || ph == "FAILED") {
			logf("wait done: %s", ph)
			return
		}
		if c.IsClosed() {
			logf("session lost")
			return
		}
		time.Sleep(time.Second)
	}
	logf("wait timed out")
}
