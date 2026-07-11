package main

import (
	"encoding/json"
	"fmt"
	"strconv"
	"strings"

	"github.com/golang-jwt/jwt/v5"
)

// Hydra's older builds validate login-request `context` as
// map[string]string, so nested data (roles, amr) is stored as JSON-encoded
// strings rather than native arrays/objects.

func normalizeAMR(raw any) []string {
	switch v := raw.(type) {
	case nil:
		return []string{"password"}
	case []any:
		out := make([]string, 0, len(v))
		for _, x := range v {
			out = append(out, fmt.Sprint(x))
		}
		return out
	default:
		return []string{fmt.Sprint(v)}
	}
}

func extractRealmRoles(claims jwt.MapClaims) []string {
	ra, _ := claims["realm_access"].(map[string]any)
	if ra == nil {
		return nil
	}
	raw, _ := ra["roles"].([]any)
	roles := make([]string, 0, len(raw))
	for _, r := range raw {
		if s, ok := r.(string); ok {
			roles = append(roles, s)
		}
	}
	return roles
}

func hydraLoginContext(subject string, roles []string, email string, emailVerified bool, amr []string) map[string]string {
	rolesJSON, _ := json.Marshal(roles)
	amrJSON, _ := json.Marshal(amr)
	return map[string]string{
		"keycloak_sub":        subject,
		"keycloak_roles_json": string(rolesJSON),
		"kc_email":            email,
		"kc_email_verified":   strconv.FormatBool(emailVerified),
		"kc_amr_json":         string(amrJSON),
	}
}

func rolesFromContext(context map[string]any) []string {
	raw, _ := context["keycloak_roles_json"].(string)
	if raw == "" {
		return nil
	}
	var roles []string
	if err := json.Unmarshal([]byte(raw), &roles); err != nil {
		return nil
	}
	return roles
}

func amrFromContext(context map[string]any) []string {
	raw, _ := context["kc_amr_json"].(string)
	if raw != "" {
		var amr []string
		if err := json.Unmarshal([]byte(raw), &amr); err == nil && len(amr) > 0 {
			return amr
		}
	}
	return []string{"password"}
}

func emailVerifiedFromContext(context map[string]any) *bool {
	raw, ok := context["kc_email_verified"].(string)
	if !ok {
		return nil
	}
	v := strings.EqualFold(raw, "true")
	return &v
}

func contains(list []string, item string) bool {
	for _, v := range list {
		if v == item {
			return true
		}
	}
	return false
}

// stringSet is a minimal set of strings used for scope entitlement math
// (requested ∩ entitled, ∪ role-gated scopes).
type stringSet map[string]struct{}

func newStringSet(items ...string) stringSet {
	s := make(stringSet, len(items))
	for _, i := range items {
		s[i] = struct{}{}
	}
	return s
}

func toStringSet(raw any) stringSet {
	items, _ := raw.([]any)
	s := make(stringSet, len(items))
	for _, i := range items {
		if str, ok := i.(string); ok {
			s[str] = struct{}{}
		}
	}
	return s
}

func (s stringSet) has(item string) bool { _, ok := s[item]; return ok }
func (s stringSet) add(item string)      { s[item] = struct{}{} }

func (s stringSet) addAll(items []string) {
	for _, i := range items {
		s[i] = struct{}{}
	}
}

func (s stringSet) intersect(other stringSet) stringSet {
	out := make(stringSet)
	for k := range s {
		if other.has(k) {
			out[k] = struct{}{}
		}
	}
	return out
}

func (s stringSet) slice() []string {
	out := make([]string, 0, len(s))
	for k := range s {
		out = append(out, k)
	}
	return out
}
