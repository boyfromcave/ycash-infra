package serve

import (
	"context"
	"io"
	"net"
	"os"
	"testing"

	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"
	"google.golang.org/grpc/metadata"

	"github.com/boyfromcave/ycash-infra/yindex/internal/store"
	"github.com/boyfromcave/ycash-infra/yindex/walletrpc"
)

// TestAnswersStateTheIndexHeight: over a real connection every address answer carries the index's height,
// not the node's, as a trailer apart from the headers; a refused question carries none. Needs a disposable
// Postgres (YINDEX_TEST_PG_URL).
func TestAnswersStateTheIndexHeight(t *testing.T) {
	url := os.Getenv("YINDEX_TEST_PG_URL")
	if url == "" {
		t.Skip("YINDEX_TEST_PG_URL not set")
	}
	ctx := context.Background()
	st, err := store.Open(ctx, url)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	index := int64(994)
	s := &Server{Store: st, Tip: func(context.Context) (int64, error) { return index, nil }, NodeTip: node(1000), MaxLag: DefaultMaxLag}
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	server := grpc.NewServer()
	walletrpc.RegisterCompactTxStreamerServer(server, s)
	go func() { _ = server.Serve(l) }()
	defer server.Stop()
	conn, err := grpc.NewClient(l.Addr().String(), grpc.WithTransportCredentials(insecure.NewCredentials()))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	c := walletrpc.NewCompactTxStreamerClient(conn)
	ask := map[string]func(...grpc.CallOption) error{
		"GetTaddressTxids": func(o ...grpc.CallOption) error {
			r, err := c.GetTaddressTxids(ctx, &walletrpc.TransparentAddressBlockFilter{Address: old, Range: &walletrpc.BlockRange{
				Start: &walletrpc.BlockID{Height: 1}, End: &walletrpc.BlockID{Height: 1000}}}, o...)
			if err == nil {
				_, err = r.Recv()
			}
			return err
		},
		"GetAddressUtxos": func(o ...grpc.CallOption) error {
			_, err := c.GetAddressUtxos(ctx, &walletrpc.GetAddressUtxosArg{Addresses: []string{old}, StartHeight: 5000}, o...)
			return err
		},
		"GetTaddressBalance": func(o ...grpc.CallOption) error {
			_, err := c.GetTaddressBalance(ctx, &walletrpc.AddressList{Addresses: []string{old}}, o...)
			return err
		},
	}
	for name, f := range ask {
		index = 994
		var header, trailer metadata.MD
		if err := f(grpc.Header(&header), grpc.Trailer(&trailer)); err != nil && err != io.EOF {
			t.Fatalf("%s: %v", name, err)
		}
		if v := trailer.Get(heightKey); len(v) != 1 || v[0] != "994" {
			t.Errorf("%s: trailer %v, want 994", name, v)
		}
		if len(header.Get("content-type")) == 0 || len(header.Get(heightKey)) != 0 {
			t.Errorf("%s: headers %v", name, header)
		}
		index, trailer = 991, nil
		if err := f(grpc.Trailer(&trailer)); err == nil || err == io.EOF || len(trailer.Get(heightKey)) != 0 {
			t.Errorf("%s refused: %v, trailer %v", name, err, trailer)
		}
	}
}
