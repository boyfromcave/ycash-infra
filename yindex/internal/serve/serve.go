// Package serve implements the five address methods of CompactTxStreamer from the index. Every
// other method returns Unimplemented: the gateway never routes them here (they are
// lightwalletd-dd's), and a client that reaches yindex directly gets a clear answer.
package serve

import (
	"context"
	"errors"
	"log"
	"math"
	"sync"
	"time"

	"google.golang.org/grpc/codes"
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

	mu       sync.Mutex
	verdicts map[[3]byte]verdict
}

// verdict is the node's last answer for one address version. It holds for every address of the
// version (the checksum is checked here), so a request with many addresses costs at most one node
// call per version, six in all, and no more in any verdictTTL.
type verdict struct {
	known bool
	at    time.Time
}

const verdictTTL = time.Minute

func (s *Server) known(ctx context.Context, version [3]byte, a string) (bool, error) {
	s.mu.Lock()
	v, ok := s.verdicts[version]
	s.mu.Unlock()
	if ok && time.Since(v.at) < verdictTTL {
		return v.known, nil
	}
	if s.KnowsAddress == nil {
		return false, nil
	}
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	known, err := s.KnowsAddress(ctx, a)
	if err != nil {
		return false, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.verdicts == nil {
		s.verdicts = map[[3]byte]verdict{}
	}
	s.verdicts[version] = verdict{known, time.Now()}
	return known, nil
}

// normalise returns the index keys of the addresses a request names, and for each key that is not
// itself an address the address the client used. A Bonsai or multisig address fails the request when
// the node does not know it or the index has not read every block for it yet: "no coins" is only ever
// said of an address that was looked up.
func (s *Server) normalise(ctx context.Context, in []string) (keys []string, shown map[string]string, err error) {
	keys = make([]string, 0, len(in))
	shown = map[string]string{}
	for _, a := range in {
		t, err := addr.Transparent(a)
		if err != nil {
			return nil, nil, status.Errorf(codes.InvalidArgument, "Invalid address: %s", a)
		}
		if key, version, ok := addr.Key(a); ok {
			known, err := s.known(ctx, version, a)
			if err != nil {
				log.Printf("serve: validateaddress: %v", err)
				return nil, nil, status.Errorf(codes.Unavailable, "cannot check %s: the node does not answer", a)
			}
			if !known {
				return nil, nil, status.Errorf(codes.InvalidArgument, "Invalid address: %s: the node does not know this address form on its network", a)
			}
			t = key
			shown[key] = a
		}
		keys = append(keys, t)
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
