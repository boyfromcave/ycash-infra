// Package serve implements the five address methods of CompactTxStreamer from the index. Every
// other method returns Unimplemented: the gateway never routes them here (they are
// lightwalletd-dd's), and a client that reaches yindex directly gets a clear answer.
package serve

import (
	"context"
	"errors"
	"log"
	"math"
	"strconv"
	"sync"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/metadata"
	"google.golang.org/grpc/status"

	"github.com/boyfromcave/ycash-infra/yindex/internal/addr"
	"github.com/boyfromcave/ycash-infra/yindex/internal/store"
	"github.com/boyfromcave/ycash-infra/yindex/walletrpc"
)

type Server struct {
	walletrpc.UnimplementedCompactTxStreamerServer
	Store *store.Store
	Tip   func(context.Context) (int64, error)
	// KnowsAddress asks the node whether it knows a Bonsai or multisig address: whether the network has
	// the form, and the node is new enough to index it. Without an answer such an address is refused.
	KnowsAddress func(context.Context, string) (bool, error)
	// NodeTip is the node's last height and when the node said it, the zero time if it never did. MaxLag is
	// how many blocks the index may be behind it; further behind, or without an answer of the node in the
	// last maxNodeSilence, every address question is refused.
	NodeTip func() (int64, time.Time)
	MaxLag  int64

	mu       sync.Mutex
	verdicts map[[3]byte]*verdict
}

// DefaultMaxLag is 8 blocks, ten minutes at Ycash's 75 seconds a block. A new block puts the index 1
// behind for one poll (2 seconds), a reorganisation as many as it replaces, plus one, for as long as
// rewriting them takes; so 8 leaves room for either and for a node that was slow to answer. Keep it
// under 10: a YEW that does not read heightKey reads only the last 10 blocks of its history again, which
// finds a transaction in a block the index did not have yet.
const DefaultMaxLag = 8

// maxNodeSilence is how long the node's last height counts without a new answer. It is asked every 2
// seconds, so a restart stays below: on mainnet a stop of at most 2 minutes (the pod's grace period) and a
// start of 45 seconds. After longer, the chain may have grown past what MaxLag allows and nobody here would know.
const maxNodeSilence = 5 * time.Minute

// heightKey is the trailer of every address answer: the block the index had read when it answered.
// lightwalletd-dd sends the same one. A client that does not know it ignores it.
const heightKey = "address-index-height"

// stateHeight puts the index's height, read before the answer's rows, in the trailers. A reorganisation
// in between can still take the last blocks away from the rows; YEW reads its last 10 blocks again.
// The headers go out first: an answer without rows would otherwise carry the trailers in its HTTP
// headers, where a browser page from another origin cannot read them.
func stateHeight(ctx context.Context, tip int64) {
	// Neither can fail in a server's call; without the height the client reads more blocks again.
	_ = grpc.SetTrailer(ctx, metadata.Pairs(heightKey, strconv.FormatInt(tip, 10)))
	_ = grpc.SendHeader(ctx, nil)
}

// fresh refuses when the index is too far behind the node to say what an address holds, and returns the
// index's height otherwise.
func (s *Server) fresh(ctx context.Context) (int64, error) {
	var node int64
	var answered time.Time
	if s.NodeTip != nil {
		node, answered = s.NodeTip()
	}
	if answered.IsZero() {
		return 0, status.Error(codes.Unavailable, "the address index cannot answer: it has not reached its node yet")
	}
	if time.Since(answered) > maxNodeSilence {
		return 0, status.Errorf(codes.Unavailable, "the address index cannot answer: its node has not answered for %d minutes, try again later", int(maxNodeSilence.Minutes()))
	}
	tip, err := s.Tip(ctx)
	if err != nil {
		log.Printf("serve: index tip: %v", err)
		return 0, status.Error(codes.Unavailable, "the address index cannot answer: its database does not answer")
	}
	if tip < 0 || node-tip > s.MaxLag {
		return 0, status.Errorf(codes.Unavailable, "the address index is still catching up: it is at block %d of %d, try again later", tip, node)
	}
	return tip, nil
}

// verdict is the node's last answer for one address version. It holds for every address of the
// version (the checksum is checked here), so a request with many addresses costs at most one node
// call per version, six in all, and no more in any verdictTTL.
type verdict struct {
	done  chan struct{} // closed when the node has answered or failed; the rest is set before
	known bool
	err   error
	until time.Time
}

const (
	verdictTTL = time.Minute
	failureTTL = 5 * time.Second
)

// Requests that need the same answer at the same time wait for one call.
func (s *Server) known(ctx context.Context, version [3]byte, a string) (bool, error) {
	if s.KnowsAddress == nil {
		return false, nil
	}
	v := s.verdict(ctx, version, a)
	select {
	case <-v.done:
		return v.known, v.err
	case <-ctx.Done():
		return false, ctx.Err()
	}
}

// verdict returns the version's verdict, answered or still on its way, and asks the node for a new one
// when there is none or it has run out.
func (s *Server) verdict(ctx context.Context, version [3]byte, a string) *verdict {
	s.mu.Lock()
	defer s.mu.Unlock()
	v := s.verdicts[version]
	if v != nil {
		select {
		case <-v.done:
			if time.Now().After(v.until) {
				v = nil
			}
		default:
		}
	}
	if v == nil {
		v = &verdict{done: make(chan struct{})}
		if s.verdicts == nil {
			s.verdicts = map[[3]byte]*verdict{}
		}
		s.verdicts[version] = v
		go func(ctx context.Context) { // not the first client's to cancel
			ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
			defer cancel()
			v.known, v.err = s.KnowsAddress(ctx, a)
			v.until = time.Now().Add(verdictTTL)
			if v.err != nil {
				v.until = time.Now().Add(failureTTL)
				log.Printf("serve: validateaddress: %v", v.err)
			}
			close(v.done)
		}(context.WithoutCancel(ctx))
	}
	return v
}

// normalise returns the index keys of the addresses a request names, and for each key that is not
// itself an address the address the client used. The request fails while the index is too far behind the
// node, and for a Bonsai or multisig address also when the node does not know it or the index has not
// read every block for it yet: "no coins" is only ever said of an address that was looked up.
// When it succeeds the answer's trailers carry the index's height.
func (s *Server) normalise(ctx context.Context, in []string) (keys []string, shown map[string]string, err error) {
	keys = make([]string, 0, len(in))
	shown = map[string]string{}
	for _, a := range in {
		t, err := addr.Transparent(a)
		if err != nil {
			return nil, nil, status.Errorf(codes.InvalidArgument, "Invalid address: %s", a)
		}
		keys = append(keys, t)
	}
	tip, err := s.fresh(ctx)
	if err != nil {
		return nil, nil, err
	}
	for i, a := range in {
		if key, version, ok := addr.Key(a); ok {
			known, err := s.known(ctx, version, a)
			if err != nil {
				return nil, nil, status.Errorf(codes.Unavailable, "cannot check %s: the node does not answer", a)
			}
			if !known {
				return nil, nil, status.Errorf(codes.InvalidArgument, "Invalid address: %s: the node does not know this address form on its network", a)
			}
			keys[i] = key
			shown[key] = a
		}
	}
	if len(shown) > 0 {
		done, err := s.Store.PQFormsIndexed(ctx)
		if err != nil {
			return nil, nil, status.Errorf(codes.Internal, "%v", err)
		}
		if !done {
			return nil, nil, status.Error(codes.Unavailable, "Bonsai and multisig addresses are not indexed yet: the index is still reading older blocks")
		}
	}
	stateHeight(ctx, tip)
	return keys, shown, nil
}

func (s *Server) GetAddressUtxos(ctx context.Context, arg *walletrpc.GetAddressUtxosArg) (*walletrpc.GetAddressUtxosReplyList, error) {
	var out walletrpc.GetAddressUtxosReplyList
	err := s.GetAddressUtxosStream(arg, &collect{ctx: ctx, f: func(r *walletrpc.GetAddressUtxosReply) error {
		out.AddressUtxos = append(out.AddressUtxos, r)
		return nil
	}})
	return &out, err
}

func (s *Server) GetAddressUtxosStream(arg *walletrpc.GetAddressUtxosArg, srv walletrpc.CompactTxStreamer_GetAddressUtxosStreamServer) error {
	addrs, shown, err := s.normalise(srv.Context(), arg.Addresses)
	if err != nil {
		return err
	}
	return s.Store.Utxos(srv.Context(), addrs, height(arg.StartHeight), int(arg.MaxEntries), func(u store.Utxo) error {
		if a, ok := shown[u.Address]; ok {
			u.Address = a
		}
		return srv.Send(&walletrpc.GetAddressUtxosReply{
			Coinbase: u.Coinbase, Address: u.Address, Txid: u.Txid, Index: u.Vout, Script: u.Script, ValueZat: u.ValueZat, Height: uint64(u.Height), // #nosec G115 -- stored heights are block heights the ingester wrote from getblock, never negative
		})
	})
}

func (s *Server) GetTaddressBalance(ctx context.Context, list *walletrpc.AddressList) (*walletrpc.Balance, error) {
	addrs, _, err := s.normalise(ctx, list.Addresses)
	if err != nil {
		return nil, err
	}
	v, err := s.Store.Balance(ctx, addrs)
	if err != nil {
		return nil, status.Errorf(codes.Internal, "%v", err)
	}
	return &walletrpc.Balance{ValueZat: v}, nil
}

func (s *Server) GetTaddressBalanceStream(srv walletrpc.CompactTxStreamer_GetTaddressBalanceStreamServer) error {
	var addrs []string
	for {
		a, err := srv.Recv()
		if err != nil {
			break
		}
		addrs = append(addrs, a.Address)
	}
	b, err := s.GetTaddressBalance(srv.Context(), &walletrpc.AddressList{Addresses: addrs})
	if err != nil {
		return err
	}
	return srv.SendAndClose(b)
}

func (s *Server) GetTaddressTxids(f *walletrpc.TransparentAddressBlockFilter, srv walletrpc.CompactTxStreamer_GetTaddressTxidsServer) error {
	keys, _, err := s.normalise(srv.Context(), []string{f.Address})
	if err != nil {
		return err
	}
	start, end := int64(0), int64(0)
	if f.Range != nil && f.Range.Start != nil {
		start = height(f.Range.Start.Height)
	}
	if f.Range != nil && f.Range.End != nil {
		end = height(f.Range.End.Height)
	}
	// An end past the node's height, often a very large number, means "up to the newest block". So what
	// counts is min(end, the node's height), and normalise has refused an index more than MaxLag below that.
	if end == 0 {
		tip, err := s.Tip(srv.Context())
		if err != nil {
			return status.Errorf(codes.Internal, "%v", err)
		}
		end = tip
	}
	return s.Store.AddressTxs(srv.Context(), keys[0], start, end, func(r store.RawTx) error {
		return srv.Send(&walletrpc.RawTransaction{Data: r.Raw, Height: uint64(r.Height)}) // #nosec G115 -- stored heights are block heights the ingester wrote from getblock, never negative
	})
}

// height converts a client-supplied block height to the index's int64, clamping instead of wrapping:
// a height above MaxInt64 is past any tip, never a negative one.
func height(h uint64) int64 {
	if h > math.MaxInt64 {
		return math.MaxInt64
	}
	return int64(h)
}

// collect adapts the unary call onto the streaming implementation.
type collect struct {
	walletrpc.CompactTxStreamer_GetAddressUtxosStreamServer
	ctx context.Context
	f   func(*walletrpc.GetAddressUtxosReply) error
}

func (c *collect) Send(r *walletrpc.GetAddressUtxosReply) error { return c.f(r) }
func (c *collect) Context() context.Context                     { return c.ctx }

var _ = errors.New
