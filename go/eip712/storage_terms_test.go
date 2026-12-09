package eip712

import (
	"encoding/json"
	"math/big"
	"os"
	"testing"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/signer/core/apitypes"
	"github.com/stretchr/testify/require"
)

// storageTermsVectors is testdata/storage_terms_vectors.json. Its _source
// fields name where each value comes from.
type storageTermsVectors struct {
	PrivateKey string         `json:"privateKey"`
	Signer     common.Address `json:"signer"`
	Domain     struct {
		ChainId           int64          `json:"chainId"`
		VerifyingContract common.Address `json:"verifyingContract"`
	} `json:"domain"`
	CreateDataSetWithStorageTerms       storageTermsVector `json:"createDataSetWithStorageTerms"`
	CreateDataSetWithLegacyStorageTerms storageTermsVector `json:"createDataSetWithLegacyStorageTerms"`
	CastAbiEncode                       struct {
		Payer           common.Address  `json:"payer"`
		ClientDataSetId int64           `json:"clientDataSetId"`
		Metadata        []MetadataEntry `json:"metadata"`
		Signature       hexutil.Bytes   `json:"signature"`
		StorageTermsId  common.Hash     `json:"storageTermsId"`
		Encoded         hexutil.Bytes   `json:"encoded"`
	} `json:"castAbiEncode"`
}

type storageTermsVector struct {
	Signature       hexutil.Bytes   `json:"signature"`
	ClientDataSetId int64           `json:"clientDataSetId"`
	Payee           common.Address  `json:"payee"`
	Metadata        []MetadataEntry `json:"metadata"`
	StorageTermsId  common.Hash     `json:"storageTermsId"`
}

func loadStorageTermsVectors(t *testing.T) storageTermsVectors {
	t.Helper()
	raw, err := os.ReadFile("testdata/storage_terms_vectors.json")
	require.NoError(t, err)
	var v storageTermsVectors
	require.NoError(t, json.Unmarshal(raw, &v))
	return v
}

func TestCreateDataSetWithStorageTermsTypeHash(t *testing.T) {
	// CREATE_DATA_SET_WITH_STORAGE_TERMS_TYPEHASH in
	// service_contracts/src/lib/LibSignatureVerification.sol at v1.7.0.
	want := crypto.Keccak256([]byte("CreateDataSetWithStorageTerms(uint256 clientDataSetId,address payee,MetadataEntry[] metadata,bytes32 storageTermsId)MetadataEntry(string key,string value)"))
	require.Equal(t, "0xb19322c85f3947e48dc1192c27f98b6b00f24a273e66fb3288a08fd82449bc4d", hexutil.Encode(want))

	typedData := apitypes.TypedData{Types: EIP712Types}
	require.Equal(t, want, []byte(typedData.TypeHash(CreateDataSetWithStorageTermsPrimaryType)))
}

func TestCreateDataSetWithStorageTermsUpstreamVectors(t *testing.T) {
	v := loadStorageTermsVectors(t)
	key, err := crypto.HexToECDSA(v.PrivateKey[2:])
	require.NoError(t, err)
	require.Equal(t, v.Signer, crypto.PubkeyToAddress(key.PublicKey))
	domain := GetDomain(big.NewInt(v.Domain.ChainId), v.Domain.VerifyingContract)

	for name, vec := range map[string]storageTermsVector{
		"storage terms ID": v.CreateDataSetWithStorageTerms,
		"all-zero ID":      v.CreateDataSetWithLegacyStorageTerms,
	} {
		t.Run(name, func(t *testing.T) {
			digest, err := GetCreateDataSetWithStorageTermsHash(
				domain, big.NewInt(vec.ClientDataSetId), vec.Payee, vec.Metadata, vec.StorageTermsId)
			require.NoError(t, err)

			// The upstream signature recovers to the upstream signer.
			recoverable := append([]byte(nil), vec.Signature...)
			recoverable[64] -= 27
			pub, err := crypto.SigToPub(digest, recoverable)
			require.NoError(t, err)
			require.Equal(t, v.Signer, crypto.PubkeyToAddress(*pub))

			// Signing is deterministic (RFC 6979), so the same key over this
			// digest reproduces the upstream signature byte for byte.
			sig, err := crypto.Sign(digest, key)
			require.NoError(t, err)
			sig[64] += 27
			require.Equal(t, []byte(vec.Signature), sig)
		})
	}
}

func TestEncodeCreateDataSetWithStorageTermsExtraData(t *testing.T) {
	v := loadStorageTermsVectors(t)
	c := v.CastAbiEncode
	encoder := NewExtraDataEncoder()
	sig := &AuthSignature{Signature: c.Signature}

	word := func(b []byte, i int) []byte { return b[i*32 : (i+1)*32] }
	wordUint := func(b []byte, i int) uint64 { return new(big.Int).SetBytes(word(b, i)).Uint64() }

	t.Run("matches cast abi-encode", func(t *testing.T) {
		got, err := encoder.EncodeCreateDataSetWithStorageTermsExtraData(
			c.Payer, big.NewInt(c.ClientDataSetId), c.Metadata, sig, c.StorageTermsId)
		require.NoError(t, err)
		require.Equal(t, hexutil.Encode(c.Encoded), hexutil.Encode(got))
	})

	ids := map[string][32]byte{
		"leading zero byte": common.HexToHash("0x00ff000000000000000000000000000000000000000000000000000000000001"),
		"all-zero":          {},
	}
	for name, id := range ids {
		t.Run(name, func(t *testing.T) {
			got, err := encoder.EncodeCreateDataSetWithStorageTermsExtraData(
				c.Payer, big.NewInt(c.ClientDataSetId), c.Metadata, sig, id)
			require.NoError(t, err)
			require.Equal(t, uint64(192), wordUint(got, 2), "keys offset selects the storage terms variant")
			require.Equal(t, id[:], word(got, 5))
		})
	}

	t.Run("legacy encoder keeps offset 160", func(t *testing.T) {
		got, err := encoder.EncodeCreateDataSetExtraData(
			c.Payer, big.NewInt(c.ClientDataSetId), c.Metadata, sig)
		require.NoError(t, err)
		require.Equal(t, uint64(160), wordUint(got, 2))
	})
}
