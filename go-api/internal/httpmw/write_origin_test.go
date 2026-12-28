package httpmw

import (
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/stretchr/testify/require"

	"github.com/lawrenceli0228/animego/go-api/internal/jwtx"
)

func TestWriteOrigin(t *testing.T) {
	t.Parallel()

	const trusted = "https://app.example.test"
	signer, err := jwtx.NewSigner("access-test-key", "refresh-test-key", time.Hour, time.Hour)
	require.NoError(t, err)
	bearer, err := signer.SignAccess(uuid.New(), uuid.New(), "reader", nil)
	require.NoError(t, err)
	middleware, err := NewWriteOrigin(trusted, signer)
	require.NoError(t, err)

	tests := []struct {
		name          string
		method        string
		path          string
		origin        []string
		referer       string
		fetchSite     string
		cookie        bool
		authorization string
		contentType   string
		wantStatus    int
	}{
		{name: "trusted write", origin: []string{trusted}, cookie: true, wantStatus: 204},
		{name: "trusted referer fallback", referer: trusted + "/settings", cookie: true, wantStatus: 204},
		{name: "missing browser source", cookie: true, wantStatus: 403},
		{name: "different origin", origin: []string{"https://other.example.test"}, cookie: true, wantStatus: 403},
		{name: "different port", origin: []string{trusted + ":444"}, cookie: true, wantStatus: 403},
		{name: "opaque origin overrides referer", origin: []string{"null"}, referer: trusted, wantStatus: 403},
		{name: "multiple origins", origin: []string{trusted, trusted}, cookie: true, wantStatus: 403},
		{name: "preflight", method: http.MethodOptions, wantStatus: 204},
		{name: "public read", method: http.MethodGet, wantStatus: 204},
		{name: "authenticated bearer", authorization: "Bearer " + bearer, cookie: true, wantStatus: 204},
		{name: "different auth scheme uses cookie", authorization: "Basic example", cookie: true, wantStatus: 403},
		{name: "bare bearer does not authenticate", authorization: "Bearer ", cookie: true, wantStatus: 403},
		{name: "invalid bearer does not exempt cookie", authorization: "Bearer invalid", cookie: true, wantStatus: 403},
		{name: "refresh uses browser source", path: "/api/auth/refresh", authorization: "Bearer " + bearer, wantStatus: 403},
		{name: "logout uses browser source", path: "/api/auth/logout", authorization: "Bearer " + bearer, wantStatus: 403},
		{name: "session revocation uses browser source", method: http.MethodDelete, path: "/api/auth/sessions", authorization: "Bearer " + bearer, wantStatus: 403},
		{name: "single session revocation uses browser source", method: http.MethodDelete, path: "/api/auth/sessions/fixture", authorization: "Bearer " + bearer, wantStatus: 403},
		{name: "auth client with JSON", path: "/api/auth/login", contentType: "application/json", wantStatus: 204},
		{name: "JSON is not browser source", path: "/api/auth/login", contentType: "application/json", fetchSite: "same-site", wantStatus: 403},
		{name: "cookie login needs source", path: "/api/auth/login", cookie: true, contentType: "application/json", wantStatus: 403},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			method := tc.method
			if method == "" {
				method = http.MethodPost
			}
			path := tc.path
			if path == "" {
				path = "/api/protected"
			}
			req := httptest.NewRequest(method, path, nil)
			for _, origin := range tc.origin {
				req.Header.Add("Origin", origin)
			}
			if tc.referer != "" {
				req.Header.Set("Referer", tc.referer)
			}
			if tc.cookie {
				req.AddCookie(&http.Cookie{Name: jwtx.SessionCookieName, Value: "test-cookie"})
			}
			req.Header.Set("Authorization", tc.authorization)
			req.Header.Set("Content-Type", tc.contentType)
			if tc.fetchSite != "" {
				req.Header.Set("Sec-Fetch-Site", tc.fetchSite)
			}

			called := false
			rec := httptest.NewRecorder()
			middleware(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				called = true
				w.WriteHeader(http.StatusNoContent)
			})).ServeHTTP(rec, req)

			require.Equal(t, tc.wantStatus, rec.Code)
			require.Equal(t, tc.wantStatus == http.StatusNoContent, called)
		})
	}
}

func TestRequireInternalRefresh(t *testing.T) {
	t.Parallel()

	const token = "test-only-internal-refresh-credential"
	for _, tc := range []struct {
		name, configured string
		headers          []string
		status           int
	}{
		{name: "configured token", configured: token, headers: []string{"Bearer " + token}, status: 204},
		{name: "missing", configured: token, status: 403},
		{name: "incorrect", configured: token, headers: []string{"Bearer invalid"}, status: 403},
		{name: "multiple", configured: token, headers: []string{"Bearer " + token, "Bearer invalid"}, status: 403},
		{name: "disabled", headers: []string{"Bearer " + token}, status: 403},
	} {
		t.Run(tc.name, func(t *testing.T) {
			req := httptest.NewRequest(http.MethodPost, "/internal/auth/refresh", nil)
			for _, header := range tc.headers {
				req.Header.Add("Authorization", header)
			}
			rec := httptest.NewRecorder()
			RequireInternalRefresh(tc.configured)(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				w.WriteHeader(http.StatusNoContent)
			})).ServeHTTP(rec, req)
			require.Equal(t, tc.status, rec.Code)
		})
	}
}

func TestRequireJSON(t *testing.T) {
	t.Parallel()

	for _, tc := range []struct {
		name, mediaType string
		status          int
	}{
		{name: "JSON", mediaType: "application/json", status: 204},
		{name: "JSON with charset", mediaType: "application/json; charset=utf-8", status: 204},
		{name: "missing media type", status: 415},
		{name: "different media type", mediaType: "text/plain", status: 415},
	} {
		t.Run(tc.name, func(t *testing.T) {
			req := httptest.NewRequest(http.MethodPost, "/api/json-fixture", nil)
			req.Header.Set("Content-Type", tc.mediaType)
			rec := httptest.NewRecorder()
			RequireJSON(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				w.WriteHeader(http.StatusNoContent)
			})).ServeHTTP(rec, req)
			require.Equal(t, tc.status, rec.Code)
		})
	}
}
