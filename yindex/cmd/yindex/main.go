// yindex: `yindex ingest` follows the node into Postgres; `yindex serve` answers the address
// methods of CompactTxStreamer from it. Configuration by environment (the chart sets it).
package main

import (
	"context"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"syscall"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/reflection"

	"github.com/boyfromcave/ycash-infra/yindex/internal/ingest"
	"github.com/boyfromcave/ycash-infra/yindex/internal/rpc"
	"github.com/boyfromcave/ycash-infra/yindex/internal/serve"
	"github.com/boyfromcave/ycash-infra/yindex/internal/store"
	"github.com/boyfromcave/ycash-infra/yindex/walletrpc"
)

// poll is how often the ingester and the servers ask the node for its height.
const poll = 2 * time.Second

func env(k, def string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return def
}

// envInt reads a whole number from lo to hi; anything else stops the start, so a typing error does not
// silently mean the default.
func envInt(k string, def, lo, hi int) int {
	v := os.Getenv(k)
	if v == "" {
		return def
	}
	n, err := strconv.Atoi(v)
	if err != nil || n < lo || n > hi {
		log.Fatalf("%s=%q: want a whole number from %d to %d", k, v, lo, hi)
	}
	return n
}

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: yindex ingest|serve")
		os.Exit(2)
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	st, err := store.Open(ctx, env("YINDEX_POSTGRES_URL", "postgres://yindex:yindex@localhost:5432/yindex?sslmode=disable"))
	if err != nil {
		log.Fatalf("postgres: %v", err)
	}
	defer st.Close()
	node := rpc.New(env("YINDEX_RPC_URL", "http://localhost:18832"), os.Getenv("YINDEX_RPC_USER"), os.Getenv("YINDEX_RPC_PASSWORD"))

	ready := func(context.Context) error { return st.Ping(ctx) }
	// /metrics (Prometheus text format, no client library): the index tip, the node tip and the lag
	// between them, for the kind demo's Grafana dashboard (plan §2 Demo), and how many blocks an older
	// yindex left to read again (0 = done). A failed read is left out rather than reported as 0.
	metrics := func(c context.Context, w http.ResponseWriter) {
		c, cancel := context.WithTimeout(c, 3*time.Second)
		defer cancel()
		tip, _, errT := st.Tip(c)
		node, errN := node.BlockCount(c)
		if errT == nil {
			fmt.Fprintf(w, "# TYPE yindex_tip_height gauge\nyindex_tip_height %d\n", tip)
		}
		if errN == nil {
			fmt.Fprintf(w, "# TYPE yindex_node_height gauge\nyindex_node_height %d\n", node)
		}
		if errT == nil && errN == nil {
			fmt.Fprintf(w, "# TYPE yindex_lag_blocks gauge\nyindex_lag_blocks %d\n", node-tip)
		}
		if next, err := st.NextRescan(c); err == nil && errT == nil {
			left := int64(0)
			if next >= 0 {
				left = tip - next + 1
			}
			fmt.Fprintf(w, "# TYPE yindex_reread_blocks_left gauge\nyindex_reread_blocks_left %d\n", left)
		}
	}
	switch os.Args[1] {
	case "ingest":
		// The beta4 coinbase-flag migration: schema.sql added the column (NULL on old rows) at
		// Open; fill it before ingesting. A no-op once done; a failure restarts the pod.
		if n, missing, err := st.BackfillCoinbase(ctx, 5000); err != nil {
			log.Fatalf("backfill coinbase: %v", err)
		} else if n > 0 || missing > 0 {
			log.Printf("backfill coinbase: %d outputs set, %d transactions not stored (left NULL)", n, missing)
		}
		g := &ingest.Ingester{RPC: node, Store: st, Poll: poll,
			RescanDuty:    envInt("YINDEX_REREAD_DUTY_PERCENT", ingest.DefaultRescanDuty, 1, 100),
			RescanFetches: envInt("YINDEX_REREAD_FETCHES", ingest.DefaultRescanFetches, 1, 64)}
		go health(env("YINDEX_HTTP_ADDR", ":9071"), ready, metrics)
		log.Fatal(g.Run(ctx))
	case "serve":
		lis, err := net.Listen("tcp", env("YINDEX_GRPC_ADDR", ":9070"))
		if err != nil {
			log.Fatal(err)
		}
		gs := grpc.NewServer()
		nodeTip := &serve.NodeTip{}
		go nodeTip.Follow(ctx, poll, node.BlockCount)
		maxLag := int64(envInt("YINDEX_MAX_LAG_BLOCKS", serve.DefaultMaxLag, 1, 1000000))
		// Ready = Postgres answers and this pod has seen the node's height. A pod that never saw it
		// refuses every request, so the others should get the traffic. "The index is behind" and "the
		// node went away" are not part of it: all pods read one index and one node Service, so all would
		// leave the Service together, and a wallet would get the gateway's bare error in place of the
		// text that says why.
		ready := func(c context.Context) error {
			if _, answered := nodeTip.Get(); answered.IsZero() {
				return errors.New("the node's height is not known yet")
			}
			return st.Ping(c)
		}
		walletrpc.RegisterCompactTxStreamerServer(gs, &serve.Server{Store: st, KnowsAddress: node.KnowsAddress, NodeTip: nodeTip.Get, MaxLag: maxLag, Tip: func(c context.Context) (int64, error) {
			h, _, err := st.Tip(c)
			return h, err
		}})
		reflection.Register(gs)
		go health(env("YINDEX_HTTP_ADDR", ":9071"), ready, metrics)
		go func() { <-ctx.Done(); gs.GracefulStop() }()
		log.Printf("yindex serve on %s", lis.Addr())
		log.Fatal(gs.Serve(lis))
	default:
		fmt.Fprintln(os.Stderr, "usage: yindex ingest|serve")
		os.Exit(2)
	}
}

func health(addr string, ready func(context.Context) error, metrics func(context.Context, http.ResponseWriter)) {
	mux := http.NewServeMux()
	mux.HandleFunc("/metrics", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/plain; version=0.0.4")
		metrics(r.Context(), w)
	})
	mux.HandleFunc("/live", func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(200) })
	mux.HandleFunc("/ready", func(w http.ResponseWriter, r *http.Request) {
		if err := ready(r.Context()); err != nil {
			http.Error(w, err.Error(), 503)
			return
		}
		w.WriteHeader(200)
	})
	// Probe and metrics port: bounded header read so a slow client cannot hold connections open (gosec G114).
	srv := &http.Server{Addr: addr, Handler: mux, ReadHeaderTimeout: 10 * time.Second}
	log.Fatal(srv.ListenAndServe())
}
