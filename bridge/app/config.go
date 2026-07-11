package main

import (
	"fmt"
	"log"
	"net/url"
	"os"
	"strings"
)

// Config holds the bridge's runtime configuration, loaded entirely from
// the environment. See README for the meaning of each variable.
type Config struct {
	HydraAdminURL           string
	KeycloakBrowserBaseURL  string
	KeycloakInternalBaseURL string
	KeycloakRealm           string
	BridgeClientID          string
	BridgeClientSecret      string
	BridgeCallbackURL       string
	RequiredRole            string
	KeycloakTLSVerify       bool
	HydraPublicLogoutURL    string
}

func requireEnv(name string) string {
	v := os.Getenv(name)
	if v == "" {
		log.Fatalf("missing required environment variable %s", name)
	}
	return v
}

func getEnv(name, fallback string) string {
	if v := os.Getenv(name); v != "" {
		return v
	}
	return fallback
}

func loadConfig() Config {
	cfg := Config{
		HydraAdminURL:           strings.TrimRight(requireEnv("HYDRA_ADMIN_URL"), "/"),
		KeycloakBrowserBaseURL:  strings.TrimRight(requireEnv("KEYCLOAK_BROWSER_BASE_URL"), "/"),
		KeycloakInternalBaseURL: strings.TrimRight(requireEnv("KEYCLOAK_INTERNAL_BASE_URL"), "/"),
		KeycloakRealm:           requireEnv("KEYCLOAK_REALM"),
		BridgeClientID:          requireEnv("BRIDGE_CLIENT_ID"),
		BridgeClientSecret:      requireEnv("BRIDGE_CLIENT_SECRET"),
		BridgeCallbackURL:       requireEnv("BRIDGE_CALLBACK_URL"),
		RequiredRole:            getEnv("REQUIRED_ROLE", "amphora:write"),
	}
	cfg.KeycloakTLSVerify = strings.ToLower(getEnv("KEYCLOAK_TLS_VERIFY", "true")) != "false"

	cbURL, err := url.Parse(cfg.BridgeCallbackURL)
	if err != nil {
		log.Fatalf("invalid BRIDGE_CALLBACK_URL %q: %v", cfg.BridgeCallbackURL, err)
	}
	logoutBase := strings.TrimRight(os.Getenv("HYDRA_PUBLIC_OAUTH_BASE"), "/")
	if logoutBase == "" {
		logoutBase = fmt.Sprintf("%s://%s/iam/oauth", cbURL.Scheme, cbURL.Host)
	}
	cfg.HydraPublicLogoutURL = logoutBase + "/oauth2/sessions/logout"

	return cfg
}
