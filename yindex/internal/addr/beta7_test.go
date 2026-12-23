// Copyright (c) 2026 The Ycash developers
// Distributed under the MIT software license, see the accompanying
// file COPYING or https://www.opensource.org/licenses/mit-license.php .

package addr

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"os"
	"testing"
)

// beta7VectorsSHA256 is the sha256 of testdata/beta7_address_vectors.json, the address rows of the
// Bonsai and multisig master files (its "sources" names them and their hashes); lightwalletd-dd
// carries the same bytes.
const beta7VectorsSHA256 = "1311150d678e9943f9af271f9ea42ff99dd5191891820bd199c0d7fde026d94a"

type beta7Row struct {
	Network, Form, Hash, Script, Reason, Address string
}

// TestBeta7Vectors: every Bonsai and multisig address decodes to its own network, form and hash, is
// kept as it is by Transparent, and has the index key its output script has; every invalid row
// (ybb…/ybk… and their test forms, truncated, extended, bad checksum, unknown version) is refused.
func TestBeta7Vectors(t *testing.T) {
	data, err := os.ReadFile("testdata/beta7_address_vectors.json")
	if err != nil {
		t.Fatal(err)
	}
	if sum := sha256.Sum256(data); hex.EncodeToString(sum[:]) != beta7VectorsSHA256 {
		t.Fatalf("beta7_address_vectors.json sha256 %x, want %s", sum, beta7VectorsSHA256)
	}
	var f struct{ Valid, Invalid []beta7Row }
	if err := json.Unmarshal(data, &f); err != nil {
		t.Fatal(err)
	}
	if len(f.Valid) != 57 || len(f.Invalid) != 30 {
		t.Fatalf("%d valid, %d invalid rows; want 57, 30", len(f.Valid), len(f.Invalid))
	}
	schemes := map[string]byte{"bonsai": bonsai, "multisig": multisig}
	versions := map[[3]byte]bool{}
	for _, v := range f.Valid {
		k, hash, ok := decodePQ(v.Address)
		if !ok || k != (pqVersion{v.Network, false, schemes[v.Form]}) || hex.EncodeToString(hash) != v.Hash {
			t.Errorf("%s: %+v %x %v, want %s %s %s", v.Address, k, hash, ok, v.Network, v.Form, v.Hash)
			continue
		}
		if again, err := encodePQ(k, hash); err != nil || again != v.Address {
			t.Errorf("%s re-encodes to %q", v.Address, again)
		}
		if got, err := Transparent(v.Address); err != nil || got != v.Address {
			t.Errorf("Transparent(%s) = %q, %v", v.Address, got, err)
		}
		script, _ := hex.DecodeString(v.Script)
		key, version, ok := Key(v.Address)
		fromScript, ok2 := ScriptKey(script)
		if !ok || !ok2 || key != fromScript || key != v.Form+":"+v.Hash {
			t.Errorf("%s: key %q %v, of its script %q %v", v.Address, key, ok, fromScript, ok2)
		}
		versions[version] = true
	}
	if len(versions) != 6 {
		t.Errorf("%d versions, want 6", len(versions))
	}
	for _, v := range f.Invalid {
		if got, err := Transparent(v.Address); err == nil {
			t.Errorf("Transparent(%s) (%s %s) = %q, want ErrInvalid", v.Address, v.Form, v.Reason, got)
		}
		if _, _, ok := Key(v.Address); ok {
			t.Errorf("Key(%s) (%s %s) decoded", v.Address, v.Form, v.Reason)
		}
	}
}

// TestKeyOldForms: the forms of before beta7 have no key of their own, by address or by script.
func TestKeyOldForms(t *testing.T) {
	for _, a := range []string{"smLnehwqrMSzBeBhChcnh6MDvaYJXFTuy13", "rqf2UsjFAdzsYwqphjSkcTigtzZv2jVWQc3F6XLvBUuVrY97KQTYq",
		"yrf1M2hF2xLQGsrzJ4ws7UbCjTiHvJxJrsFGg1im6SnVT6iCwEd3r", ""} {
		if key, _, ok := Key(a); ok {
			t.Errorf("Key(%q) = %q", a, key)
		}
	}
	h := make([]byte, 32)
	for _, tail := range [][]byte{{0x51, 0xc2}, {0x52, 0xc2}, {0x53, 0xc3}, {0x51, 0xc3}, {0x54, 0xc2}, {0x53}, {0x53, 0xc2, 0x00}} {
		if key, ok := ScriptKey(append(append([]byte{0x20}, h...), tail...)); ok {
			t.Errorf("ScriptKey(…%x) = %q", tail, key)
		}
	}
}
