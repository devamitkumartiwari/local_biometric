#include "include/local_biometric/local_biometric_plugin.h"
#include "local_biometric_api.g.h"

#include <flutter/plugin_registrar_windows.h>
#include <windows.h>

#include <UserConsentVerifierInterop.h>

#include <algorithm>
#include <cwctype>
#include <atomic>
#include <memory>
#include <optional>
#include <string>
#include <vector>

#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Security.Credentials.h>
#include <winrt/Windows.Security.Credentials.UI.h>
#include <winrt/Windows.Security.Cryptography.Core.h>
#include <winrt/Windows.Security.Cryptography.h>
#include <winrt/Windows.Storage.Streams.h>

#include "LocalNCryptDecryptor.h"

using namespace winrt::Windows::Security::Credentials;
using winrt::Windows::Foundation::AsyncStatus;
using winrt::Windows::Foundation::IAsyncOperation;
using winrt::Windows::Security::Credentials::UI::UserConsentVerificationResult;
using winrt::Windows::Security::Credentials::UI::UserConsentVerifier;
using winrt::Windows::Security::Credentials::UI::UserConsentVerifierAvailability;
using winrt::Windows::Security::Cryptography::Core::CryptographicPublicKeyBlobType;
using namespace winrt::Windows::Security::Cryptography;
using namespace winrt::Windows::Storage::Streams;

namespace local_biometric {

namespace {

std::wstring Utf8ToWide(const std::string& s) {
  if (s.empty()) return std::wstring();
  int size = MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), nullptr, 0);
  std::wstring result(size, L'\0');
  MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), result.data(), size);
  return result;
}

std::string WideToUtf8(std::wstring_view s) {
  if (s.empty()) return std::string();
  int size = WideCharToMultiByte(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), nullptr, 0, nullptr, nullptr);
  std::string result(size, '\0');
  WideCharToMultiByte(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), result.data(), size, nullptr, nullptr);
  return result;
}

std::wstring KeyAliasToName(const std::string* key_alias) {
  return key_alias ? Utf8ToWide(*key_alias) : L"LocalDefault";
}

// --- Alias index ---
//
// KeyCredentialManager can open, create and delete a credential by name but can't list them, so
// the plugin records every alias it creates under
// HKCU\Software\local_biometric\<app>\Aliases, one value per alias. <app> is a hash of the
// executable's path, so two apps on the same account don't see each other's aliases. Backs
// listIdentityAliases and revokeAllIdentities. Aliases created before 0.0.6 are added the next time
// they are used (signPayload / getIdentityStatus), and the default identity is always included.
constexpr wchar_t kDefaultAliasMarker[] = L"__default__";

std::wstring AliasIndexKeyPath() {
  wchar_t path[MAX_PATH] = {};
  GetModuleFileNameW(nullptr, path, MAX_PATH);
  std::wstring exe(path);
  std::transform(exe.begin(), exe.end(), exe.begin(),
                 [](wchar_t c) { return static_cast<wchar_t>(::towlower(c)); });
  // FNV-1a, spelled out so the key name doesn't depend on the standard library's std::hash.
  uint64_t hash = 14695981039346656037ULL;
  for (wchar_t c : exe) {
    hash ^= static_cast<uint64_t>(c);
    hash *= 1099511628211ULL;
  }
  wchar_t hex[17] = {};
  swprintf_s(hex, L"%016llx", static_cast<unsigned long long>(hash));
  return std::wstring(L"Software\\local_biometric\\") + hex + L"\\Aliases";
}

std::wstring AliasIndexName(const std::string* key_alias) {
  return key_alias ? Utf8ToWide(*key_alias) : std::wstring(kDefaultAliasMarker);
}

bool RecordAlias(const std::wstring& index_name) {
  HKEY key = nullptr;
  if (RegCreateKeyExW(HKEY_CURRENT_USER, AliasIndexKeyPath().c_str(), 0, nullptr, 0, KEY_SET_VALUE,
                      nullptr, &key, nullptr) != ERROR_SUCCESS) {
    return false;
  }
  DWORD one = 1;
  LSTATUS status = RegSetValueExW(key, index_name.c_str(), 0, REG_DWORD,
                                  reinterpret_cast<const BYTE*>(&one), sizeof(one));
  RegCloseKey(key);
  return status == ERROR_SUCCESS;
}

void ForgetAlias(const std::wstring& index_name) {
  HKEY key = nullptr;
  if (RegOpenKeyExW(HKEY_CURRENT_USER, AliasIndexKeyPath().c_str(), 0, KEY_SET_VALUE, &key) ==
      ERROR_SUCCESS) {
    RegDeleteValueW(key, index_name.c_str());
    RegCloseKey(key);
  }
}

// nullopt when the index exists but can't be read; an empty list when there is none yet.
std::optional<std::vector<std::wstring>> ReadAliasIndex() {
  HKEY key = nullptr;
  LSTATUS open = RegOpenKeyExW(HKEY_CURRENT_USER, AliasIndexKeyPath().c_str(), 0, KEY_QUERY_VALUE, &key);
  if (open == ERROR_FILE_NOT_FOUND) return std::vector<std::wstring>();
  if (open != ERROR_SUCCESS) return std::nullopt;
  std::vector<std::wstring> names;
  for (DWORD i = 0;; ++i) {
    wchar_t name[16384];
    DWORD len = 16384;
    LSTATUS st = RegEnumValueW(key, i, name, &len, nullptr, nullptr, nullptr, nullptr);
    if (st == ERROR_NO_MORE_ITEMS) break;
    if (st != ERROR_SUCCESS) {
      RegCloseKey(key);
      return std::nullopt;
    }
    names.emplace_back(name, len);
  }
  RegCloseKey(key);
  return names;
}

// Index value name -> KeyCredentialManager credential name.
std::wstring CredentialNameForIndex(const std::wstring& index_name) {
  return index_name == kDefaultAliasMarker ? std::wstring(L"LocalDefault") : index_name;
}

std::string PemWrap(const std::string& base64_body, const char* label) {
  std::string pem = "-----BEGIN ";
  pem += label;
  pem += "-----\n";
  for (size_t i = 0; i < base64_body.size(); i += 64) {
    pem += base64_body.substr(i, 64);
    pem += "\n";
  }
  pem += "-----END ";
  pem += label;
  pem += "-----\n";
  return pem;
}

std::string HexEncode(const std::vector<uint8_t>& bytes) {
  static const char kHex[] = "0123456789abcdef";
  std::string out;
  out.reserve(bytes.size() * 2);
  for (uint8_t b : bytes) {
    out.push_back(kHex[b >> 4]);
    out.push_back(kHex[b & 0xF]);
  }
  return out;
}

// Strict: pairs of ASCII hex digits, no separators. Invalid digits used to decode as 0.
std::optional<std::vector<uint8_t>> HexDecode(const std::string& hex) {
  auto hex_val = [](char c) -> int {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
  };
  if (hex.size() % 2 != 0) return std::nullopt;
  std::vector<uint8_t> out;
  out.reserve(hex.size() / 2);
  for (size_t i = 0; i + 1 < hex.size(); i += 2) {
    int hi = hex_val(hex[i]);
    int lo = hex_val(hex[i + 1]);
    if (hi < 0 || lo < 0) return std::nullopt;
    out.push_back(static_cast<uint8_t>((hi << 4) | lo));
  }
  return out;
}

std::vector<uint8_t> BufferToBytes(IBuffer const& buffer) {
  auto reader = DataReader::FromBuffer(buffer);
  std::vector<uint8_t> bytes(buffer.Length());
  if (!bytes.empty()) {
    reader.ReadBytes(bytes);
  }
  return bytes;
}

std::vector<uint8_t> PublicKeySpki(KeyCredential const& cred) {
  return BufferToBytes(cred.RetrievePublicKey(CryptographicPublicKeyBlobType::X509SubjectPublicKeyInfo));
}

IBuffer BytesToBuffer(const std::vector<uint8_t>& bytes) {
  DataWriter writer;
  writer.WriteBytes(bytes);
  return writer.DetachBuffer();
}

std::string Base64Encode(const std::vector<uint8_t>& bytes) {
  return WideToUtf8(CryptographicBuffer::EncodeToBase64String(BytesToBuffer(bytes)).c_str());
}

std::vector<uint8_t> Base64Decode(const std::string& s) {
  return BufferToBytes(CryptographicBuffer::DecodeFromBase64String(winrt::to_hstring(s)));
}

// Formats key/signature bytes per an IdentityKeyFormat/IdentitySignatureFormat
// ordinal. `has_pem` distinguishes IdentityKeyFormat (0=base64,1=pem,2=hex,3=raw)
// from IdentitySignatureFormat/IdentityPayloadFormat (0=base64,1=hex,2=raw).
// "raw" is treated the same as base64 for this String-typed output, matching
// the Android/iOS convention (real raw bytes are only exposed via the
// separate *_bytes fields, which this plugin does not yet populate -- see
// the file-level TODO note near IdentitySignatureResult below).
std::string FormatBytes(const std::vector<uint8_t>& bytes, int format_ordinal, bool has_pem,
                         const char* pem_label) {
  if (has_pem) {
    switch (format_ordinal) {
      case 1:  // pem
        return PemWrap(Base64Encode(bytes), pem_label);
      case 2:  // hex
        return HexEncode(bytes);
      default:  // base64 or raw
        return Base64Encode(bytes);
    }
  }
  switch (format_ordinal) {
    case 1:  // hex
      return HexEncode(bytes);
    default:  // base64 or raw
      return Base64Encode(bytes);
  }
}

// base64 and raw both decode as base64, as on Android and iOS/macOS (earlier versions took
// "raw" as the string's UTF-8 bytes here only, which can't carry binary ciphertext). nullopt for
// a payload that doesn't decode: DecodeFromBase64String throws on invalid input.
std::optional<std::vector<uint8_t>> DecodePayload(const std::string& payload, int payload_format_ordinal) {
  if (payload_format_ordinal == 1) return HexDecode(payload);
  try {
    return Base64Decode(payload);
  } catch (winrt::hresult_error const&) {
    return std::nullopt;
  }
}

IdentityDecryptResult MapNCryptResult(const NCryptDecryptResult& decrypt_result, bool as_text) {
  IdentityDecryptResult res;
  if (decrypt_result.success) {
    // Matches Android's convention (LocalBiometricPlugin.kt: `String(decrypted)`): the
    // plaintext bytes are interpreted directly as a UTF-8 string, not base64-encoded.
    if (as_text) {
      res.set_decrypted_data(std::string(decrypt_result.plaintext.begin(), decrypt_result.plaintext.end()));
    }
    res.set_decrypted_bytes(decrypt_result.plaintext);
    res.set_code(IdentityError::kSuccess);
    return res;
  }
  res.set_error(decrypt_result.error_message);
  if (decrypt_result.error_kind == "user_canceled") {
    res.set_code(IdentityError::kUserCanceled);
  } else if (decrypt_result.error_kind == "not_found") {
    res.set_code(IdentityError::kKeyNotFound);
  } else if (decrypt_result.error_kind == "not_supported") {
    res.set_code(IdentityError::kNotSupported);
  } else {
    res.set_code(IdentityError::kUnknown);
  }
  return res;
}

IdentityError MapConsentResult(UserConsentVerificationResult r) {
  switch (r) {
    case UserConsentVerificationResult::Verified:
      return IdentityError::kSuccess;
    case UserConsentVerificationResult::DeviceNotPresent:
      return IdentityError::kNotSupported;
    case UserConsentVerificationResult::NotConfiguredForUser:
      return IdentityError::kNotEnrolled;
    case UserConsentVerificationResult::DisabledByPolicy:
    case UserConsentVerificationResult::DeviceBusy:
      return IdentityError::kNotAvailable;
    case UserConsentVerificationResult::RetriesExhausted:
      return IdentityError::kLockedOut;
    case UserConsentVerificationResult::Canceled:
      return IdentityError::kUserCanceled;
    default:
      return IdentityError::kUnknown;
  }
}

IdentityError MapKeyCredentialStatus(KeyCredentialStatus status) {
  switch (status) {
    case KeyCredentialStatus::Success:
      return IdentityError::kSuccess;
    case KeyCredentialStatus::UserCanceled:
      return IdentityError::kUserCanceled;
    case KeyCredentialStatus::UserPrefersPassword:
      return IdentityError::kNotSupported;
    case KeyCredentialStatus::CredentialAlreadyExists:
      return IdentityError::kKeyAlreadyExists;
    case KeyCredentialStatus::SecurityDeviceLocked:
      return IdentityError::kLockedOut;
    case KeyCredentialStatus::NotFound:
      return IdentityError::kKeyNotFound;
    case KeyCredentialStatus::UnknownError:
    default:
      return IdentityError::kUnknown;
  }
}

}  // namespace

class LocalBiometricPlugin : public flutter::Plugin, public LocalBiometricApi {
 public:
  static void RegisterWithRegistrar(flutter::PluginRegistrarWindows* registrar) {
    auto plugin = std::make_unique<LocalBiometricPlugin>(registrar);
    LocalBiometricApi::SetUp(registrar->messenger(), plugin.get());
    registrar->AddPlugin(std::move(plugin));
  }

  explicit LocalBiometricPlugin(flutter::PluginRegistrarWindows* registrar) : registrar_(registrar) {}

  // Windows Hello availability, from UserConsentVerifier.
  // Windows Hello always offers the PIN, and the plugin can't tell a fingerprint reader from a
  // face camera, so availableBiometrics stays empty and strong == weak == available.
  void CheckAvailability(std::function<void(ErrorOr<IdentityAvailability> reply)> result) override {
    UserConsentVerifier::CheckAvailabilityAsync().Completed([result](auto const& op, auto status) {
      IdentityAvailability res;
      bool available = false;
      UserConsentVerifierAvailability availability = UserConsentVerifierAvailability::DeviceNotPresent;
      if (status == AsyncStatus::Completed) {
        availability = op.GetResults();
        available = availability == UserConsentVerifierAvailability::Available;
      }
      res.set_can_authenticate(available);
      res.set_has_enrolled_biometrics(availability != UserConsentVerifierAvailability::NotConfiguredForUser &&
                                      availability != UserConsentVerifierAvailability::DeviceNotPresent);
      res.set_has_strong_biometric(available);
      res.set_has_weak_biometric(available);
      res.set_weak_only(false);
      res.set_available_biometrics(::flutter::EncodableList());
      switch (availability) {
        case UserConsentVerifierAvailability::Available:
          break;
        case UserConsentVerifierAvailability::NotConfiguredForUser:
          res.set_reason("NOT_ENROLLED");
          break;
        case UserConsentVerifierAvailability::DisabledByPolicy:
          res.set_reason("DISABLED_BY_POLICY");
          break;
        case UserConsentVerifierAvailability::DeviceBusy:
          res.set_reason("NOT_AVAILABLE");
          break;
        default:
          res.set_reason("NOT_SUPPORTED");
          break;
      }
      result(res);
    });
  }

  void EnrollIdentity(const std::string* keyAlias, const IdentityEnrollmentConfig* config,
                       const IdentityKeyFormat& keyFormat, const std::string* promptMessage,
                       std::function<void(ErrorOr<IdentityEnrollmentResult> reply)> result) override {
    // KeyCredentialManager only creates RSA-2048 keys, and can't say whether the TPM holds them.
    // Earlier versions created an RSA key for an ECDSA request and returned success.
    auto unsupported = [&](const char* message) {
      IdentityEnrollmentResult res;
      res.set_code(IdentityError::kNotSupported);
      res.set_error(message);
      result(res);
    };
    if (config) {
      if (config->signature_type() && *config->signature_type() == IdentitySignatureType::kEcdsa) {
        return unsupported("Windows Hello keys are RSA-2048 only");
      }
      if (config->key_size() && *config->key_size() != 2048) {
        return unsupported("Windows Hello keys are RSA-2048 only");
      }
      if (config->require_hardware_backed() && *config->require_hardware_backed()) {
        return unsupported("The plugin can't confirm that Windows Hello keeps this key in the TPM");
      }
      if (config->unlocked_device_required() && *config->unlocked_device_required()) {
        return unsupported("unlockedDeviceRequired isn't available on Windows");
      }
    }

    auto name = KeyAliasToName(keyAlias);
    auto index_name = AliasIndexName(keyAlias);
    // Recorded before the prompt, so a key that gets created is always listed.
    if (!RecordAlias(index_name)) {
      IdentityEnrollmentResult res;
      res.set_code(IdentityError::kNotAvailable);
      res.set_error("Could not record the alias in the registry");
      result(res);
      return;
    }
    auto option = (config && config->fail_if_exists() && *config->fail_if_exists())
                      ? KeyCredentialCreationOption::FailIfExists
                      : KeyCredentialCreationOption::ReplaceExisting;
    int key_format = static_cast<int>(keyFormat);

    KeyCredentialManager::RequestCreateAsync(name, option)
        .Completed([result, name, index_name, key_format](auto const& op, auto status) {
          IdentityEnrollmentResult res;
          if (status == AsyncStatus::Completed && op.GetResults().Status() == KeyCredentialStatus::Success) {
            auto spki = PublicKeySpki(op.GetResults().Credential());
            res.set_code(IdentityError::kSuccess);
            res.set_public_key(FormatBytes(spki, key_format, /*has_pem=*/true, "PUBLIC KEY"));
            res.set_public_key_bytes(spki);
            res.set_algorithm("RSA");
            res.set_key_size(2048);
            res.set_is_hybrid_mode(false);
            res.set_authentication_type(IdentityAuthType::kUnknown);
            result(res);
            return;
          }
          res.set_code(status == AsyncStatus::Completed ? MapKeyCredentialStatus(op.GetResults().Status())
                                                        : IdentityError::kUnknown);
          // Nothing was created: drop the alias again unless an older key still has it.
          KeyCredentialManager::OpenAsync(name).Completed([result, res, index_name](auto const& open, auto s) {
            if (s == AsyncStatus::Completed && open.GetResults().Status() == KeyCredentialStatus::NotFound) {
              ForgetAlias(index_name);
            }
            result(res);
          });
        });
  }

  void SignPayload(const std::string& payload, const std::string* keyAlias,
                    const IdentitySignatureConfig* config, const IdentitySignatureFormat& signatureFormat,
                    const IdentityKeyFormat& keyFormat, const std::string* promptMessage,
                    std::function<void(ErrorOr<IdentitySignatureResult> reply)> result) override {
    SignInternal(std::vector<uint8_t>(payload.begin(), payload.end()), keyAlias, signatureFormat,
                 keyFormat, result);
  }

  void SignPayloadBytes(const std::vector<uint8_t>& payload, const std::string* keyAlias,
                         const IdentitySignatureConfig* config, const IdentitySignatureFormat& signatureFormat,
                         const IdentityKeyFormat& keyFormat, const std::string* promptMessage,
                         std::function<void(ErrorOr<IdentitySignatureResult> reply)> result) override {
    SignInternal(payload, keyAlias, signatureFormat, keyFormat, result);
  }

  // Real RSA-OAEP-SHA256 decryption via the low-level CNG NCrypt API.
  // WARNING: this relies on an undocumented Windows property to arm the
  // Windows Hello prompt -- see LocalNCryptDecryptor.h for the full risk
  // disclosure. `promptMessage`/`config` are accepted for API symmetry with
  // the other platforms but are not used: NCrypt's Passport-provider prompt
  // UI is controlled by Windows itself, the same as it is for the existing
  // KeyCredentialManager-based sign path.
  void DecryptPayload(const std::string& payload, const std::string* keyAlias,
                       const IdentityPayloadFormat& payloadFormat, const IdentityDecryptConfig* config,
                       const std::string* promptMessage,
                       std::function<void(ErrorOr<IdentityDecryptResult> reply)> result) override {
    auto ciphertext = DecodePayload(payload, static_cast<int>(payloadFormat));
    if (!ciphertext || ciphertext->empty()) {
      IdentityDecryptResult res;
      res.set_code(IdentityError::kInvalidInput);
      res.set_error("Invalid payload");
      result(res);
      return;
    }
    result(MapNCryptResult(NCryptDecryptWithPassportKey(KeyAliasToName(keyAlias), *ciphertext), /*as_text=*/true));
  }

  void DecryptPayloadBytes(const std::vector<uint8_t>& payload, const std::string* keyAlias,
                            const IdentityDecryptConfig* config, const std::string* promptMessage,
                            std::function<void(ErrorOr<IdentityDecryptResult> reply)> result) override {
    if (payload.empty()) {
      IdentityDecryptResult res;
      res.set_code(IdentityError::kInvalidInput);
      res.set_error("Empty payload");
      result(res);
      return;
    }
    result(MapNCryptResult(NCryptDecryptWithPassportKey(KeyAliasToName(keyAlias), payload), /*as_text=*/false));
  }

  // Earlier versions returned true without deleting anything.
  void RevokeIdentity(const std::string* keyAlias, std::function<void(ErrorOr<bool> reply)> result) override {
    DeleteCredential(KeyAliasToName(keyAlias), AliasIndexName(keyAlias), result);
  }

  void RevokeAllIdentities(std::function<void(ErrorOr<bool> reply)> result) override {
    auto index = ReadAliasIndex();
    if (!index) {
      result(false);
      return;
    }
    auto names = *index;
    if (std::find(names.begin(), names.end(), std::wstring(kDefaultAliasMarker)) == names.end()) {
      names.emplace_back(kDefaultAliasMarker);
    }
    struct State {
      std::atomic<size_t> remaining;
      std::atomic<bool> all_ok{true};
      std::function<void(ErrorOr<bool> reply)> result;
    };
    auto state = std::make_shared<State>();
    state->remaining = names.size();
    state->result = result;
    for (const auto& index_name : names) {
      DeleteCredential(CredentialNameForIndex(index_name), index_name, [state](ErrorOr<bool> reply) {
        if (reply.has_error() || !reply.value()) state->all_ok = false;
        if (--state->remaining == 0) state->result(state->all_ok.load());
      });
    }
  }

  void ListIdentityAliases(std::function<void(ErrorOr<::flutter::EncodableList> reply)> result) override {
    auto index = ReadAliasIndex();
    if (!index) {
      result(FlutterError("notAvailable", "Could not read the alias index from the registry"));
      return;
    }
    ::flutter::EncodableList list;
    for (const auto& index_name : *index) {
      if (index_name == kDefaultAliasMarker) {
        list.insert(list.begin(), ::flutter::EncodableValue());
      } else {
        list.emplace_back(WideToUtf8(index_name));
      }
    }
    result(list);
  }

  void SupportedKeySizes(const IdentitySignatureType& type,
                         std::function<void(ErrorOr<::flutter::EncodableList> reply)> result) override {
    ::flutter::EncodableList list;
    if (type == IdentitySignatureType::kRsa) list.emplace_back(static_cast<int64_t>(2048));
    result(list);
  }

  // Opening a credential shows no prompt. Earlier versions returned an empty IdentityInfo.
  void GetIdentityStatus(const std::string* keyAlias, bool checkValidity, const IdentityKeyFormat& keyFormat,
                          std::function<void(ErrorOr<IdentityInfo> reply)> result) override {
    int key_format = static_cast<int>(keyFormat);
    auto index_name = AliasIndexName(keyAlias);
    KeyCredentialManager::OpenAsync(KeyAliasToName(keyAlias))
        .Completed([result, key_format, index_name](auto const& op, auto status) {
          if (status != AsyncStatus::Completed) {
            result(FlutterError("notAvailable", "Windows Hello could not be queried"));
            return;
          }
          auto open = op.GetResults();
          IdentityInfo info;
          if (open.Status() == KeyCredentialStatus::NotFound) {
            info.set_exists(false);
            result(info);
            return;
          }
          if (open.Status() != KeyCredentialStatus::Success) {
            result(FlutterError("notAvailable", "Windows Hello could not open the credential"));
            return;
          }
          RecordAlias(index_name);  // Backfills aliases created before the index existed.
          auto spki = PublicKeySpki(open.Credential());
          info.set_exists(true);
          info.set_is_valid(true);
          info.set_algorithm("RSA");
          info.set_key_size(2048);
          info.set_is_hybrid_mode(false);
          info.set_public_key(FormatBytes(spki, key_format, /*has_pem=*/true, "PUBLIC KEY"));
          // Windows Hello keys always need the user, always accept the PIN, and survive a new
          // fingerprint or face.
          info.set_requires_authentication(true);
          info.set_allows_device_credentials(true);
          info.set_invalidated_by_biometric_enrollment(false);
          result(info);
        });
  }

  // Windows Hello presence check through UserConsentVerifier, parented to the Flutter window so
  // the dialog shows in front of it. Windows Hello always
  // offers the PIN, so allowDeviceCredentials: false can't be enforced here.
  void VerifyPresence(const std::string& promptMessage, const PresencePromptConfig* config,
                       std::function<void(ErrorOr<PresencePromptResult> reply)> result) override {
    std::wstring message = Utf8ToWide(promptMessage);
    if (message.find_first_not_of(L" \t\r\n") == std::wstring::npos) message = L"Authenticate";

    IAsyncOperation<UserConsentVerificationResult> op{nullptr};
    try {
      HWND hwnd = RootWindow();
      if (hwnd) {
        auto interop = winrt::get_activation_factory<UserConsentVerifier, IUserConsentVerifierInterop>();
        winrt::hstring reason(message);
        op = winrt::capture<IAsyncOperation<UserConsentVerificationResult>>(
            interop, &::IUserConsentVerifierInterop::RequestVerificationForWindowAsync, hwnd,
            reinterpret_cast<HSTRING>(winrt::get_abi(reason)));
      } else {
        op = UserConsentVerifier::RequestVerificationAsync(winrt::hstring(message));
      }
    } catch (winrt::hresult_error const& e) {
      PresencePromptResult res;
      res.set_success(false);
      res.set_code(IdentityError::kPromptError);
      res.set_error(WideToUtf8(e.message().c_str()));
      res.set_native_error_code(std::to_string(static_cast<int32_t>(e.code())));
      result(res);
      return;
    }

    op.Completed([result](auto const& done, auto status) {
      PresencePromptResult res;
      if (status != AsyncStatus::Completed) {
        res.set_success(false);
        res.set_code(IdentityError::kUnknown);
        result(res);
        return;
      }
      auto verification = done.GetResults();
      auto code = MapConsentResult(verification);
      res.set_success(code == IdentityError::kSuccess);
      res.set_code(code);
      res.set_native_error_code(std::to_string(static_cast<int>(verification)));
      if (code == IdentityError::kSuccess) res.set_authentication_type(IdentityAuthType::kUnknown);
      result(res);
    });
  }

  // True when Windows Hello is set up and usable. Earlier versions always returned true.
  void IsDeviceSecure(std::function<void(ErrorOr<bool> reply)> result) override {
    UserConsentVerifier::CheckAvailabilityAsync().Completed([result](auto const& op, auto status) {
      result(status == AsyncStatus::Completed && op.GetResults() == UserConsentVerifierAvailability::Available);
    });
  }

  // No enrollment-change tracking on Windows (Windows Hello keys aren't invalidated by a new
  // fingerprint or face), so there is nothing to acknowledge.
  void AcknowledgeIdentityChange(std::function<void(ErrorOr<void> reply)> result) override {
    result(ErrorOr<void>());
  }

  // `KeyCredentialManager`/the CNG NCrypt path this plugin uses both drive their prompt UI
  // entirely inside Windows Hello itself, with no cancellation handle exposed back to the
  // caller -- there is nothing here to cancel.
  //
  // `requireAuthentication` (IdentityEnrollmentConfig), `persistAcrossBackgrounding` (all four
  // configs), `sensitiveTransaction` (PresencePromptConfig) and `fallbackButtonText` are likewise
  // not read anywhere in this file: Windows Hello always requires its own gating with no opt-out,
  // backgrounding interruption/retry has no Windows analog in this plugin's current
  // implementation, and Windows Hello has neither a passive-match confirmation step nor a
  // custom button.
  void StopAuthentication(std::function<void(ErrorOr<bool> reply)> result) override { result(false); }

  // Stub: Windows Hello enrollment lives in Settings > Accounts > Sign-in options and has no
  // supported API to open it for a specific biometric strength, so report that nothing opened.
  void OpenBiometricEnrollment(const IdentityBiometricStrength& strength,
                               std::function<void(ErrorOr<bool> reply)> result) override {
    result(false);
  }

 private:
  flutter::PluginRegistrarWindows* registrar_;

  HWND RootWindow() const {
    if (!registrar_ || !registrar_->GetView()) return nullptr;
    HWND view = registrar_->GetView()->GetNativeWindow();
    return view ? ::GetAncestor(view, GA_ROOT) : nullptr;
  }

  // Deletes the credential, then confirms it's gone (DeleteAsync fails for a name that doesn't
  // exist, which counts as deleted). Reports true only when no credential is left.
  static void DeleteCredential(std::wstring name, std::wstring index_name,
                               std::function<void(ErrorOr<bool> reply)> result) {
    KeyCredentialManager::DeleteAsync(name).Completed([result, name, index_name](auto const&, auto) {
      KeyCredentialManager::OpenAsync(name).Completed([result, index_name](auto const& op, auto status) {
        bool gone = status == AsyncStatus::Completed && op.GetResults().Status() == KeyCredentialStatus::NotFound;
        if (gone) ForgetAlias(index_name);
        result(gone);
      });
    });
  }

  // Shared by SignPayload/SignPayloadBytes.
  void SignInternal(std::vector<uint8_t> payload, const std::string* keyAlias,
                     const IdentitySignatureFormat& signatureFormat, const IdentityKeyFormat& keyFormat,
                     std::function<void(ErrorOr<IdentitySignatureResult> reply)> result) {
    auto name = KeyAliasToName(keyAlias);
    auto index_name = AliasIndexName(keyAlias);
    int sig_format = static_cast<int>(signatureFormat);
    int key_format = static_cast<int>(keyFormat);
    KeyCredentialManager::OpenAsync(name).Completed(
        [result, payload = std::move(payload), sig_format, key_format, index_name](auto const& op, auto status) {
          if (status != AsyncStatus::Completed) {
            IdentitySignatureResult res;
            res.set_code(IdentityError::kUnknown);
            result(res);
            return;
          }
          auto openRes = op.GetResults();
          if (openRes.Status() != KeyCredentialStatus::Success) {
            IdentitySignatureResult res;
            res.set_code(MapKeyCredentialStatus(openRes.Status()));
            result(res);
            return;
          }

          auto cred = openRes.Credential();
          // KeyCredential::RetrievePublicKey is synchronous; earlier versions called a
          // RetrievePublicKeyAsync that KeyCredential doesn't have.
          std::string publicKeyStr = FormatBytes(PublicKeySpki(cred), key_format, /*has_pem=*/true, "PUBLIC KEY");

          cred.RequestSignAsync(BytesToBuffer(payload))
              .Completed([result, publicKeyStr, sig_format, index_name](auto const& signOp, auto signStatus) {
                IdentitySignatureResult res;
                if (signStatus == AsyncStatus::Completed) {
                  auto signRes = signOp.GetResults();
                  if (signRes.Status() == KeyCredentialStatus::Success) {
                    auto sigBytes = BufferToBytes(signRes.Signature());
                    RecordAlias(index_name);  // Backfills aliases created before the index existed.
                    res.set_code(IdentityError::kSuccess);
                    res.set_signature(FormatBytes(sigBytes, sig_format, /*has_pem=*/false, nullptr));
                    res.set_signature_bytes(sigBytes);
                    res.set_public_key(publicKeyStr);
                    res.set_algorithm("RSA");
                    res.set_key_size(2048);
                    res.set_authentication_type(IdentityAuthType::kUnknown);
                  } else {
                    res.set_code(MapKeyCredentialStatus(signRes.Status()));
                  }
                } else {
                  res.set_code(IdentityError::kUnknown);
                }
                result(res);
              });
        });
  }
};

}  // namespace local_biometric

void LocalBiometricPluginRegisterWithRegistrar(FlutterDesktopPluginRegistrarRef registrar) {
  local_biometric::LocalBiometricPlugin::RegisterWithRegistrar(
      flutter::PluginRegistrarManager::GetInstance()->GetRegistrar<flutter::PluginRegistrarWindows>(registrar));
}
