package anime

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/stretchr/testify/require"

	dbgen "github.com/lawrenceli0228/animego/go-api/internal/db/gen"
	"github.com/lawrenceli0228/animego/go-api/internal/testutil"
)

func TestWatchers_VisibilityInListAndTotal(t *testing.T) {
	ctx := t.Context()
	pool := testutil.NewWebPool(t, ctx, testutil.SetupPG(t))
	_, err := pool.Exec(ctx, `INSERT INTO anime_cache (anilist_id) VALUES (42), (43)`)
	require.NoError(t, err)
	_, err = pool.Exec(ctx, `INSERT INTO users (username, email, password, is_public) VALUES
		('alice', 'alice@example.test', 'fixture', true),
		('bob', 'bob@example.test', 'fixture', true),
		('private-reader', 'private@example.test', 'fixture', false),
		('finished', 'finished@example.test', 'fixture', true)`)
	require.NoError(t, err)
	_, err = pool.Exec(ctx, `INSERT INTO subscriptions (user_id, anilist_id, status)
		SELECT id, 42, CASE WHEN username = 'finished' THEN 'completed' ELSE 'watching' END FROM users
		UNION ALL
		SELECT id, 43, 'watching' FROM users WHERE username = 'private-reader'`)
	require.NoError(t, err)

	handler := watchersRouter(dbgen.New(pool))
	get := func(path string) watchersResponse {
		t.Helper()
		rec := httptest.NewRecorder()
		handler.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, path, nil))
		require.Equal(t, http.StatusOK, rec.Code, rec.Body.String())
		var response watchersResponse
		require.NoError(t, json.Unmarshal(rec.Body.Bytes(), &response))
		return response
	}

	require.Equal(t, int64(2), get("/api/anime/42/watchers?limit=1").Total)
	mixed := get("/api/anime/42/watchers")
	require.Equal(t, int64(2), mixed.Total)
	require.ElementsMatch(t, []watcherItem{{Username: "alice"}, {Username: "bob"}}, mixed.Data)
	require.Equal(t, watchersResponse{Data: []watcherItem{}}, get("/api/anime/43/watchers"))

	_, err = pool.Exec(ctx, "UPDATE users SET is_public = false WHERE username = 'alice'")
	require.NoError(t, err)
	require.Equal(t, watchersResponse{Data: []watcherItem{{Username: "bob"}}, Total: 1}, get("/api/anime/42/watchers"))
}
