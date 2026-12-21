package relayws

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/gorilla/websocket"
)

// CheckPairing only requests a challenge. It never signs it, so probing an
// existing identity cannot replace a live daemon or announce it as online.
func CheckPairing(ctx context.Context, url, machineID string) error {
	ctx, cancel := context.WithTimeout(ctx, 4*time.Second)
	defer cancel()
	conn, _, err := websocket.DefaultDialer.DialContext(ctx, url, nil)
	if err != nil {
		return err
	}
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { _ = conn.Close() })
	defer stop()
	conn.SetReadLimit(4096)
	if err := writeJSONTo(conn, RegisterMessage{Type: MessageTypeRegister, Role: RoleMachine, MachineID: machineID}); err != nil {
		return err
	}
	var reply struct {
		Type  MessageType `json:"type"`
		Nonce string      `json:"nonce"`
		Error string      `json:"error"`
	}
	if err := conn.ReadJSON(&reply); err != nil {
		return err
	}
	switch {
	case reply.Type == MessageTypeChallenge && reply.Nonce != "":
		return nil
	case reply.Type == MessageTypeError && reply.Error == ErrMachineRevoked.Error():
		return ErrMachineRevoked
	case reply.Type == MessageTypeError:
		return fmt.Errorf("relay registration: %s", reply.Error)
	default:
		return errors.New("unexpected relay challenge")
	}
}
