package db

import (
	"context"
	"encoding/json"
)

// Review lists only metadata unless a case ID explicitly selects an export.
// Every write is checked again under the same locks as inbound delivery.
func Review(ctx context.Context, database, id, keep string) (json.RawMessage, error) {
	if id == "" && keep == "" {
		return exchange(ctx, database, "conflicts", nil, nil)
	}
	req, err := json.Marshal(map[string]string{"id": id, "keep": keep})
	if err != nil {
		return nil, err
	}
	return exchange(ctx, database, "resolve", req, nil)
}
