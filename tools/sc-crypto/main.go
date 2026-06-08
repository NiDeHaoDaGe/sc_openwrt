// sc-crypto — minimal AES-128-GCM helper for the OpenWrt sc-station shell
// client. Mirrors the middleware crypto contract (internal/crypto/aesgcm.go)
// EXACTLY so the same encrypted requests interoperate:
//
//	key  = PBKDF2-HMAC-SHA256(password, salt=password, iter=10000, keyLen=16)
//	iv   = 12 random bytes (sent base64 in the `x-salt` header)
//	body = base64( AES-128-GCM(key, iv).Seal(plaintext) )   // ciphertext||tag
//
// Why a tiny Go binary instead of openssl/lua: busybox openssl on OpenWrt does
// not expose AEAD/GCM via the CLI, and pure-shell PBKDF2 is impractical. This
// is cross-compiled per-arch (CGO disabled → static, runs on musl) by
// tools/build-station.sh, exactly like the mihomo binary. PBKDF2 is
// implemented inline with the standard library so `go build` needs no module
// download (offline / dependency-free build).
//
// Commands:
//
//	sc-crypto salt
//	    Print base64(random 12-byte IV) on one line. For GET requests that only
//	    need the x-salt header (no body to encrypt; the middleware tolerates
//	    plaintext query values and leaves the empty body alone).
//
//	sc-crypto encrypt <password>
//	    Read plaintext from stdin. Print base64(iv) on line 1 and
//	    base64(ciphertext||tag) on line 2. The SAME iv is used for the x-salt
//	    header and the body encryption. For POST request bodies (login).
//
//	sc-crypto decrypt <password> <base64-iv>
//	    Read base64(ciphertext||tag) from stdin, print the decrypted plaintext.
//	    sc-api keeps responses plaintext (it never sends x-encrypt-response), so
//	    this is unused in the normal flow — kept for debugging / completeness.
package main

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"fmt"
	"io"
	"os"
)

const (
	ivLen     = 12
	keyLen    = 16 // 128-bit AES
	pbkdf2Itr = 10000
)

// pbkdf2SHA256 implements PBKDF2-HMAC-SHA256 (RFC 2898) using only the standard
// library, so we don't pull in golang.org/x/crypto (keeps the build offline).
// Matches golang.org/x/crypto/pbkdf2.Key(password, salt, iter, keyLen, sha256.New),
// which is what the middleware uses.
func pbkdf2SHA256(password, salt []byte, iter, keyLength int) []byte {
	hLen := sha256.Size // 32
	numBlocks := (keyLength + hLen - 1) / hLen
	dk := make([]byte, 0, numBlocks*hLen)
	var blockIdx [4]byte
	for block := 1; block <= numBlocks; block++ {
		// U1 = HMAC(password, salt || INT_32_BE(block))
		blockIdx[0] = byte(block >> 24)
		blockIdx[1] = byte(block >> 16)
		blockIdx[2] = byte(block >> 8)
		blockIdx[3] = byte(block)
		mac := hmac.New(sha256.New, password)
		mac.Write(salt)
		mac.Write(blockIdx[:])
		u := mac.Sum(nil)
		t := make([]byte, len(u))
		copy(t, u)
		// U_n = HMAC(password, U_{n-1});  T = U1 ^ U2 ^ ... ^ U_iter
		for n := 2; n <= iter; n++ {
			mac.Reset()
			mac.Write(u)
			u = mac.Sum(nil)
			for i := range t {
				t[i] ^= u[i]
			}
		}
		dk = append(dk, t...)
	}
	return dk[:keyLength]
}

func newAEAD(password string) (cipher.AEAD, error) {
	pw := []byte(password)
	key := pbkdf2SHA256(pw, pw, pbkdf2Itr, keyLen)
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	return cipher.NewGCM(block)
}

func die(msg string) {
	fmt.Fprintln(os.Stderr, "sc-crypto: "+msg)
	os.Exit(1)
}

func randomIV() []byte {
	iv := make([]byte, ivLen)
	if _, err := rand.Read(iv); err != nil {
		die("rand: " + err.Error())
	}
	return iv
}

func main() {
	if len(os.Args) < 2 {
		die("usage: sc-crypto salt | encrypt <password> | decrypt <password> <b64iv>")
	}

	switch os.Args[1] {
	case "salt":
		// Just an x-salt header value for body-less (GET) requests.
		fmt.Println(base64.StdEncoding.EncodeToString(randomIV()))

	case "encrypt":
		if len(os.Args) < 3 {
			die("encrypt needs <password>")
		}
		aead, err := newAEAD(os.Args[2])
		if err != nil {
			die("cipher: " + err.Error())
		}
		plain, err := io.ReadAll(os.Stdin)
		if err != nil {
			die("read stdin: " + err.Error())
		}
		iv := randomIV()
		ct := aead.Seal(nil, iv, plain, nil) // ciphertext || tag
		// line 1 = x-salt (base64 iv); line 2 = body (base64 ct||tag). Same iv.
		fmt.Println(base64.StdEncoding.EncodeToString(iv))
		fmt.Println(base64.StdEncoding.EncodeToString(ct))

	case "decrypt":
		if len(os.Args) < 4 {
			die("decrypt needs <password> <b64iv>")
		}
		aead, err := newAEAD(os.Args[2])
		if err != nil {
			die("cipher: " + err.Error())
		}
		iv, err := base64.StdEncoding.DecodeString(os.Args[3])
		if err != nil || len(iv) != ivLen {
			die("bad iv")
		}
		in, err := io.ReadAll(os.Stdin)
		if err != nil {
			die("read stdin: " + err.Error())
		}
		raw, err := base64.StdEncoding.DecodeString(string(bytes.TrimSpace(in)))
		if err != nil {
			die("base64: " + err.Error())
		}
		plain, err := aead.Open(nil, iv, raw, nil)
		if err != nil {
			die("decrypt: " + err.Error())
		}
		os.Stdout.Write(plain)

	default:
		die("unknown command " + os.Args[1])
	}
}
