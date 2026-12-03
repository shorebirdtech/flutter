// Copyright 2013 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include "flutter/shell/common/shorebird/engine_callbacks.h"

#include <string>
#include <vector>

#include "openssl/bytestring.h"
#include "openssl/err.h"
#include "openssl/evp.h"
#include "openssl/nid.h"
#include "openssl/rsa.h"
#include "openssl/sha.h"

namespace flutter {
namespace shorebird {

namespace {

// Forwards a response to the updater's C callbacks.
class CallbackHandler : public HttpResponseHandler {
 public:
  explicit CallbackHandler(const ShorebirdHttpResponseCallbacks& callbacks)
      : callbacks_(callbacks) {}

  bool OnResponse(int status, const std::vector<HttpHeader>& headers) override {
    // HttpURLConnection reports -1 for a response with no valid status line.
    if (status < 100 || status > 599) {
      bad_status_ = true;
      return false;
    }
    std::vector<ShorebirdHttpHeader> c_headers;
    c_headers.reserve(headers.size());
    for (const auto& header : headers) {
      c_headers.push_back({header.name.c_str(), header.value.c_str()});
    }
    aborted_ = !callbacks_.on_response(callbacks_.context,
                                       static_cast<uint16_t>(status),
                                       c_headers.data(), c_headers.size());
    return !aborted_;
  }

  bool OnBody(const uint8_t* data, size_t length) override {
    aborted_ = !callbacks_.on_body(callbacks_.context, data, length);
    return !aborted_;
  }

  // The updater stopped the request, however the platform then reported it.
  bool aborted() const { return aborted_; }
  bool bad_status() const { return bad_status_; }

 private:
  const ShorebirdHttpResponseCallbacks& callbacks_;
  bool aborted_ = false;
  bool bad_status_ = false;
};

int32_t ToCode(HttpResult result) {
  switch (result) {
    case HttpResult::kOk:
      return SHOREBIRD_HTTP_OK;
    case HttpResult::kTransportError:
      return SHOREBIRD_HTTP_TRANSPORT_ERROR;
    case HttpResult::kTlsError:
      return SHOREBIRD_HTTP_TLS_ERROR;
    case HttpResult::kProtocolError:
      return SHOREBIRD_HTTP_PROTOCOL_ERROR;
    case HttpResult::kAborted:
      return SHOREBIRD_HTTP_ABORTED;
    case HttpResult::kInvalidRequest:
      return SHOREBIRD_HTTP_INVALID_REQUEST;
  }
  return SHOREBIRD_HTTP_TRANSPORT_ERROR;
}

#if defined(SHOREBIRD_PLATFORM_HTTP_CLIENT)
int32_t PlatformHttpRequest(const ShorebirdHttpRequest* request,
                            const ShorebirdHttpResponseCallbacks* callbacks) {
  return ForwardHttpRequest(request, callbacks, SendHttpRequest);
}
#endif

}  // namespace

int32_t ForwardHttpRequest(const ShorebirdHttpRequest* request,
                           const ShorebirdHttpResponseCallbacks* callbacks,
                           HttpSender send) {
  if (request == nullptr || callbacks == nullptr ||
      request->method == nullptr || request->url == nullptr ||
      callbacks->on_response == nullptr || callbacks->on_body == nullptr ||
      (request->header_count > 0 && request->headers == nullptr) ||
      (request->body_length > 0 && request->body == nullptr)) {
    return SHOREBIRD_HTTP_INVALID_REQUEST;
  }
  HttpRequest http_request;
  http_request.method = request->method;
  http_request.url = request->url;
  http_request.timeout_ms = request->timeout_ms;
  for (size_t i = 0; i < request->header_count; i++) {
    const ShorebirdHttpHeader& header = request->headers[i];
    if (header.name == nullptr || header.value == nullptr) {
      return SHOREBIRD_HTTP_INVALID_REQUEST;
    }
    http_request.headers.push_back({header.name, header.value});
  }
  if (request->body_length > 0) {
    http_request.body.assign(reinterpret_cast<const char*>(request->body),
                             request->body_length);
  }
  CallbackHandler handler(*callbacks);
  std::string error;
  int32_t code = ToCode(send(http_request, handler, &error));
  if (handler.aborted()) {
    code = SHOREBIRD_HTTP_ABORTED;
  } else if (handler.bad_status()) {
    code = SHOREBIRD_HTTP_PROTOCOL_ERROR;
    error = "The response had no valid HTTP status.";
  }
  // The updater logs this and puts it in the failure event, so it says what
  // the platform said rather than just the code.
  if (code != SHOREBIRD_HTTP_OK && code != SHOREBIRD_HTTP_ABORTED &&
      callbacks->on_error != nullptr && !error.empty()) {
    callbacks->on_error(callbacks->context, error.c_str());
  }
  return code;
}

namespace {

// Parses the app's `patch_public_key` (base64-decoded) into the RSA key that
// verifies its patches, or null if it isn't one.
//
// Two forms are accepted:
//  - A DER SubjectPublicKeyInfo, which names its algorithm by OID, so a later
//    release can move to another algorithm without a new key format. Only
//    rsaEncryption is accepted today; any other algorithm (including RSA-PSS)
//    is rejected.
//  - A DER PKCS#1 RSAPublicKey (a bare modulus and exponent), which older CLIs
//    write and which apps built before the SubjectPublicKeyInfo form expect.
// The two can't be confused: both are a SEQUENCE, but a SubjectPublicKeyInfo's
// first element is a SEQUENCE (the AlgorithmIdentifier) and an RSAPublicKey's
// is an INTEGER (the modulus).
bssl::UniquePtr<RSA> ParsePatchPublicKey(const uint8_t* der, size_t length) {
  CBS cbs;
  CBS_init(&cbs, der, length);
  bssl::UniquePtr<EVP_PKEY> key(EVP_parse_public_key(&cbs));
  if (key && CBS_len(&cbs) == 0) {
    if (EVP_PKEY_id(key.get()) != EVP_PKEY_RSA) {
      return nullptr;
    }
    return bssl::UniquePtr<RSA>(EVP_PKEY_get1_RSA(key.get()));
  }
  ERR_clear_error();
  return bssl::UniquePtr<RSA>(RSA_public_key_from_bytes(der, length));
}

}  // namespace

bool UpdaterVerifySignature(const uint8_t* public_key,
                            uintptr_t public_key_length,
                            const uint8_t* message,
                            uintptr_t message_length,
                            const uint8_t* signature,
                            uintptr_t signature_length) {
  if ((public_key == nullptr && public_key_length > 0) ||
      (message == nullptr && message_length > 0) ||
      (signature == nullptr && signature_length > 0)) {
    return false;
  }
  bool valid = false;
  bssl::UniquePtr<RSA> rsa = ParsePatchPublicKey(public_key, public_key_length);
  if (rsa) {
    // The same check the Rust updater made with ring's
    // RSA_PKCS1_2048_8192_SHA256: a 2048 to 8192 bit modulus, and an
    // RSASSA-PKCS1-v1_5 SHA-256 signature.
    unsigned bits = RSA_bits(rsa.get());
    if (bits >= 2048 && bits <= 8192) {
      uint8_t digest[SHA256_DIGEST_LENGTH];
      SHA256(message, message_length, digest);
      valid = RSA_verify(NID_sha256, digest, sizeof(digest), signature,
                         signature_length, rsa.get()) == 1;
    }
  }
  ERR_clear_error();
  return valid;
}

const ShorebirdEngineCallbacks& UpdaterEngineCallbacks() {
  static const ShorebirdEngineCallbacks callbacks = {
#if defined(SHOREBIRD_PLATFORM_HTTP_CLIENT)
      PlatformHttpRequest,
#else
      nullptr,
#endif
      UpdaterVerifySignature,
  };
  return callbacks;
}

}  // namespace shorebird
}  // namespace flutter
