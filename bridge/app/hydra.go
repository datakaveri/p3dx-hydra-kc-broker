package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
)

// hydraChallengeExpiredError mirrors Hydra's 410 response for an expired
// login/consent challenge, which the caller must treat differently from a
// generic Hydra failure (the user just needs to restart the flow).
type hydraChallengeExpiredError struct{}

func (hydraChallengeExpiredError) Error() string {
	return "Hydra challenge expired. Please restart the login flow."
}

type hydraClient struct {
	baseURL string
	http    *http.Client
}

func (h *hydraClient) get(path string, params url.Values) (map[string]any, error) {
	u := h.baseURL + path
	if len(params) > 0 {
		u += "?" + params.Encode()
	}
	resp, err := h.http.Get(u)
	if err != nil {
		return nil, fmt.Errorf("GET %s: %w", u, err)
	}
	defer resp.Body.Close()
	return decodeHydraResponse(resp)
}

func (h *hydraClient) put(path string, params url.Values, body any) (map[string]any, error) {
	u := h.baseURL + path
	if len(params) > 0 {
		u += "?" + params.Encode()
	}
	payload, err := json.Marshal(body)
	if err != nil {
		return nil, fmt.Errorf("encode request body: %w", err)
	}
	req, err := http.NewRequest(http.MethodPut, u, bytes.NewReader(payload))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := h.http.Do(req)
	if err != nil {
		return nil, fmt.Errorf("PUT %s: %w", u, err)
	}
	defer resp.Body.Close()
	return decodeHydraResponse(resp)
}

func decodeHydraResponse(resp *http.Response) (map[string]any, error) {
	body, _ := io.ReadAll(resp.Body)
	if resp.StatusCode == http.StatusGone {
		return nil, hydraChallengeExpiredError{}
	}
	if resp.StatusCode >= 400 {
		return nil, fmt.Errorf("hydra %s %s returned %d: %s", resp.Request.Method, resp.Request.URL.Path, resp.StatusCode, body)
	}
	var out map[string]any
	if err := json.Unmarshal(body, &out); err != nil {
		return nil, fmt.Errorf("decode hydra response: %w", err)
	}
	return out, nil
}
