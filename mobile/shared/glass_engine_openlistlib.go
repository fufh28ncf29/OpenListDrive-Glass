// Embedded into OpenListTeam/OpenList-Mobile `openlistlib` package during mobile/core.sh
// so iOS/LiveContainer (`Openlistlib.xcframework`) and Android (`openlist.aar`) run
// an independent local Glass Engine in-process with ZERO extra dynamic libraries!
package openlistlib

import (
	"strconv"

	glassmobile "github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/mobile"
)

func StartGlassEngine(dataDir, token, deviceID string) (string, error) {
	port, err := glassmobile.StartEmbedded(dataDir, token, deviceID)
	if err != nil {
		return "", err
	}
	return strconv.Itoa(port), nil
}

func StopGlassEngine() {
	glassmobile.StopEmbedded()
}
