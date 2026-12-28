package httpmw

import (
	"crypto/subtle"
	"errors"
	"mime"
	"net/http"
	"net/url"
	"strings"

	"github.com/lawrenceli0228/animego/go-api/internal/httpx"
	"github.com/lawrenceli0228/animego/go-api/internal/jwtx"
)

// NewWriteOrigin checks the provenance of public API writes before they reach
// the activity recorder or any handler. Origin-less CLI requests remain
// supported when no browser credentials are used.
func NewWriteOrigin(clientOrigin string, signer *jwtx.Signer) (func(http.Handler) http.Handler, error) {
	trusted := requestOrigin(strings.TrimSuffix(clientOrigin, "/"), false)
	if trusted == "" {
		return nil, errors.New("CLIENT_ORIGIN must be an HTTP or HTTPS origin")
	}

	return func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if !strings.HasPrefix(r.URL.Path, "/api/") || readOnlyMethod(r.Method) ||
				writeOriginAllowed(r, trusted, signer) {
				next.ServeHTTP(w, r)
				return
			}
			writeForbidden(w)
		})
	}, nil
}

func writeOriginAllowed(r *http.Request, trusted string, signer *jwtx.Signer) bool {
	origins := r.Header.Values("Origin")
	referers := r.Header.Values("Referer")
	if len(origins) == 1 && requestOrigin(origins[0], false) == trusted {
		return true
	}
	if len(origins) == 0 && len(referers) == 1 && requestOrigin(referers[0], true) == trusted {
		return true
	}

	// These handlers use the refresh cookie even if a bearer is present.
	path := r.URL.Path
	if path == "/api/auth/refresh" || path == "/api/auth/logout" ||
		path == "/api/auth/sessions" || strings.HasPrefix(path, "/api/auth/sessions/") {
		return false
	}

	publicAuthJSON := authJSONPath(path)
	if !publicAuthJSON && signer.HasVerifiedBearer(r) {
		return true
	}
	if len(origins) != 0 || len(referers) != 0 || len(r.Header.Values("Sec-Fetch-Site")) != 0 ||
		hasSessionCookie(r) {
		return false
	}
	// Browser form encodings cannot establish a session; clients calling
	// public credential endpoints without browser headers must send JSON.
	return !publicAuthJSON || isJSONRequest(r)
}

func readOnlyMethod(method string) bool {
	switch method {
	case http.MethodGet, http.MethodHead, http.MethodOptions:
		return true
	default:
		return false
	}
}

func authJSONPath(path string) bool {
	switch path {
	case "/api/auth/login", "/api/auth/register", "/api/auth/forgot-password":
		return true
	default:
		return strings.HasPrefix(path, "/api/auth/reset-password/")
	}
}

func hasSessionCookie(r *http.Request) bool {
	for _, name := range []string{jwtx.SessionCookieName, jwtx.AccessTokenCookieName, "refreshToken"} {
		if c, err := r.Cookie(name); err == nil && c.Value != "" {
			return true
		}
	}
	return false
}

func requestOrigin(raw string, allowPath bool) string {
	if strings.ContainsAny(raw, " \t\r\n") {
		return ""
	}
	u, err := url.Parse(raw)
	if err != nil || u == nil || u.User != nil || u.Hostname() == "" ||
		(u.Scheme != "http" && u.Scheme != "https") {
		return ""
	}
	if !allowPath && (u.Path != "" || u.ForceQuery || u.RawQuery != "" || strings.Contains(raw, "#")) {
		return ""
	}

	host := strings.ToLower(u.Host)
	if port := u.Port(); (u.Scheme == "http" && port == "80") || (u.Scheme == "https" && port == "443") {
		host = strings.TrimSuffix(host, ":"+port)
	}
	return u.Scheme + "://" + host
}

// RequireJSON guards only routes that take a JSON request body.
func RequireJSON(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !isJSONRequest(r) {
			httpx.Fail(w, httpx.NewError(http.StatusUnsupportedMediaType, httpx.CodeBadRequest, "Content-Type must be application/json"))
			return
		}
		next.ServeHTTP(w, r)
	})
}

func isJSONRequest(r *http.Request) bool {
	values := r.Header.Values("Content-Type")
	if len(values) != 1 {
		return false
	}
	mediaType, _, err := mime.ParseMediaType(values[0])
	return err == nil && mediaType == "application/json"
}

// RequireInternalRefresh authenticates the Next server. The refresh handler
// still authenticates the user's own session with its refresh cookie.
func RequireInternalRefresh(secret string) func(http.Handler) http.Handler {
	return func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			headers := r.Header.Values("Authorization")
			if secret != "" && len(headers) == 1 {
				token, ok := strings.CutPrefix(headers[0], "Bearer ")
				if ok && subtle.ConstantTimeCompare([]byte(secret), []byte(token)) == 1 {
					next.ServeHTTP(w, r)
					return
				}
			}
			writeForbidden(w)
		})
	}
}

func writeForbidden(w http.ResponseWriter) {
	httpx.Fail(w, httpx.NewError(http.StatusForbidden, httpx.CodeForbidden, "Forbidden"))
}
