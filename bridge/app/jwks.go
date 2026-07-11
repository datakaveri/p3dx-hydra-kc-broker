package main

import (
	"crypto/rsa"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"math/big"
	"net/http"
	"sync"
	"time"

	"github.com/golang-jwt/jwt/v5"
)

// minRefreshInterval bounds how often we re-fetch the JWKS document when a
// kid isn't found in the cache, so a burst of tokens signed by an unknown
// key can't be used to hammer the Keycloak certs endpoint.
const minRefreshInterval = 2 * time.Second

// jwksVerifier fetches and verifies RS256-signed ID tokens against a
// Keycloak realm's JWKS endpoint. There is no fallback to unverified
// decoding: if the signature can't be checked, verify returns an error.
type jwksVerifier struct {
	url  string
	http *http.Client

	mu        sync.RWMutex
	keys      map[string]*rsa.PublicKey
	fetchedAt time.Time
}

func newJWKSVerifier(certsURL string, httpClient *http.Client) *jwksVerifier {
	return &jwksVerifier{
		url:  certsURL,
		http: httpClient,
		keys: make(map[string]*rsa.PublicKey),
	}
}

type jwksDoc struct {
	Keys []struct {
		Kty string `json:"kty"`
		Kid string `json:"kid"`
		N   string `json:"n"`
		E   string `json:"e"`
	} `json:"keys"`
}

func (v *jwksVerifier) lookup(kid string) *rsa.PublicKey {
	v.mu.RLock()
	defer v.mu.RUnlock()
	return v.keys[kid]
}

func (v *jwksVerifier) refresh() error {
	v.mu.RLock()
	stale := time.Since(v.fetchedAt) >= minRefreshInterval
	v.mu.RUnlock()
	if !stale {
		return nil
	}

	resp, err := v.http.Get(v.url)
	if err != nil {
		return fmt.Errorf("fetch JWKS %s: %w", v.url, err)
	}
	defer resp.Body.Close()
	if resp.StatusCode >= 300 {
		return fmt.Errorf("JWKS endpoint %s returned %d", v.url, resp.StatusCode)
	}

	var doc jwksDoc
	if err := json.NewDecoder(resp.Body).Decode(&doc); err != nil {
		return fmt.Errorf("decode JWKS %s: %w", v.url, err)
	}

	keys := make(map[string]*rsa.PublicKey, len(doc.Keys))
	for _, k := range doc.Keys {
		if k.Kty != "RSA" || k.Kid == "" {
			continue
		}
		pub, err := rsaPublicKeyFromJWK(k.N, k.E)
		if err != nil {
			continue
		}
		keys[k.Kid] = pub
	}

	v.mu.Lock()
	v.keys = keys
	v.fetchedAt = time.Now()
	v.mu.Unlock()
	return nil
}

func rsaPublicKeyFromJWK(nStr, eStr string) (*rsa.PublicKey, error) {
	nBytes, err := base64.RawURLEncoding.DecodeString(nStr)
	if err != nil {
		return nil, fmt.Errorf("decode modulus: %w", err)
	}
	eBytes, err := base64.RawURLEncoding.DecodeString(eStr)
	if err != nil {
		return nil, fmt.Errorf("decode exponent: %w", err)
	}
	e := 0
	for _, b := range eBytes {
		e = e<<8 | int(b)
	}
	if e == 0 {
		return nil, errors.New("invalid exponent")
	}
	return &rsa.PublicKey{N: new(big.Int).SetBytes(nBytes), E: e}, nil
}

func (v *jwksVerifier) keyFunc(token *jwt.Token) (any, error) {
	kid, _ := token.Header["kid"].(string)
	if kid == "" {
		return nil, errors.New("token header missing kid")
	}
	if key := v.lookup(kid); key != nil {
		return key, nil
	}
	if err := v.refresh(); err != nil {
		return nil, err
	}
	if key := v.lookup(kid); key != nil {
		return key, nil
	}
	return nil, fmt.Errorf("no JWKS key found for kid %q", kid)
}

// verify checks the ID token's RS256 signature (and standard exp/nbf/iat
// claims) against the realm's JWKS. Audience is intentionally not
// validated: Keycloak sets `aud` to "account" or multiple audiences that
// don't necessarily include the bridge's client id.
func (v *jwksVerifier) verify(idToken string) (jwt.MapClaims, error) {
	claims := jwt.MapClaims{}
	parser := jwt.NewParser(jwt.WithValidMethods([]string{"RS256"}))
	if _, err := parser.ParseWithClaims(idToken, claims, v.keyFunc); err != nil {
		return nil, err
	}
	return claims, nil
}
