//
//  SquirrelR2Sync.swift
//  Squirrel
//
//  Pure-Swift S3 / Cloudflare R2 client using CryptoKit AWS Signature Version 4.
//  Zero external dependencies; supports push, pull, connection test, and remote file listing.
//

import CryptoKit
import Foundation

struct R2Config {
  var endpoint: String
  var bucket: String
  var accessKey: String
  var secretKey: String
  var deviceId: String

  var isConfigured: Bool {
    !endpoint.isEmpty && !bucket.isEmpty && !accessKey.isEmpty && !secretKey.isEmpty
  }

  private static let endpointKey = "YuanziR2Endpoint"
  private static let bucketKey = "YuanziR2Bucket"
  private static let accessKeyKey = "YuanziR2AccessKey"
  private static let secretKeyKey = "YuanziR2SecretKey"
  private static let deviceIdKey = "YuanziR2DeviceId"
  static let lastSyncTimeKey = "YuanziR2LastSyncTime"
  static let lastSyncStatusKey = "YuanziR2LastSyncStatus"

  static func sanitizeDeviceId(_ raw: String) -> String {
    let cleaned = raw
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
      .replacingOccurrences(of: " ", with: "-")
      .filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == ".") }
    return cleaned.isEmpty ? "mac" : String(cleaned.prefix(48))
  }

  static func load() -> R2Config {
    let ud = UserDefaults.standard
    let defaultDev = sanitizeDeviceId(Host.current().localizedName ?? "mac")
    let savedDev = ud.string(forKey: deviceIdKey) ?? ""
    let dev = savedDev.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? defaultDev : sanitizeDeviceId(savedDev)
    return R2Config(
      endpoint: (ud.string(forKey: endpointKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
      bucket: (ud.string(forKey: bucketKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
      accessKey: (ud.string(forKey: accessKeyKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
      secretKey: (ud.string(forKey: secretKeyKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
      deviceId: dev
    )
  }

  func save() {
    let ud = UserDefaults.standard
    ud.set(endpoint.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")), forKey: Self.endpointKey)
    ud.set(bucket.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")), forKey: Self.bucketKey)
    ud.set(accessKey.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.accessKeyKey)
    ud.set(secretKey.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.secretKeyKey)
    ud.set(Self.sanitizeDeviceId(deviceId), forKey: Self.deviceIdKey)
    ud.synchronize()
  }
}

struct R2ObjectInfo {
  let key: String
  let size: Int64
  let lastModified: String
}

final class SquirrelR2Client {
  private let config: R2Config
  private let region = "auto"
  private let service = "s3"

  init(config: R2Config) {
    self.config = config
  }

  private static func hex(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
  }

  private static func sha256Hex(_ data: Data) -> String {
    hex(Data(SHA256.hash(data: data)))
  }

  private static func hmacSHA256(key: Data, msg: String) -> Data {
    let sym = SymmetricKey(data: key)
    return Data(HMAC<SHA256>.authenticationCode(for: Data(msg.utf8), using: sym))
  }

  private static func uriEncode(_ str: String, encodeSlash: Bool = true) -> String {
    var allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~")
    if !encodeSlash { allowed.insert("/") }
    return str.addingPercentEncoding(withAllowedCharacters: allowed) ?? str
  }

  private func buildSignedRequest(
    method: String,
    key: String = "",
    queryItems: [(String, String)] = [],
    body: Data = Data(),
    contentType: String? = nil
  ) throws -> URLRequest {
    let base = config.endpoint.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
    guard let baseURL = URL(string: base), let host = baseURL.host else {
      throw NSError(domain: "R2", code: 1, userInfo: [NSLocalizedDescriptionKey: "Endpoint URL 格式无效"])
    }
    let portSuffix = baseURL.port.map { ":\($0)" } ?? ""
    let hostHeader = host + portSuffix

    let cleanBucket = Self.uriEncode(config.bucket, encodeSlash: true)
    let cleanKey = key.isEmpty ? "" : "/" + Self.uriEncode(key, encodeSlash: false)
    let canonicalURI = "/\(cleanBucket)\(cleanKey)"

    let sortedQuery = queryItems
      .map { (Self.uriEncode($0.0, encodeSlash: true), Self.uriEncode($0.1, encodeSlash: true)) }
      .sorted { $0.0 < $1.0 }
    let canonicalQuery = sortedQuery.map { "\($0.0)=\($0.1)" }.joined(separator: "&")

    let urlString = base + canonicalURI + (canonicalQuery.isEmpty ? "" : "?\(canonicalQuery)")
    guard let url = URL(string: urlString) else {
      throw NSError(domain: "R2", code: 2, userInfo: [NSLocalizedDescriptionKey: "无法构建请求地址"])
    }

    let now = Date()
    let amzFmt = DateFormatter()
    amzFmt.locale = Locale(identifier: "en_US_POSIX")
    amzFmt.timeZone = TimeZone(secondsFromGMT: 0)
    amzFmt.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
    let amzDate = amzFmt.string(from: now)
    let dateStamp = String(amzDate.prefix(8))

    let payloadHash = Self.sha256Hex(body)
    var headers: [(String, String)] = [
      ("host", hostHeader),
      ("x-amz-content-sha256", payloadHash),
      ("x-amz-date", amzDate)
    ]
    if let ct = contentType {
      headers.append(("content-type", ct))
    }
    headers.sort { $0.0 < $1.0 }

    let canonicalHeaders = headers.map { "\($0.0):\($0.1)\n" }.joined()
    let signedHeaders = headers.map { $0.0 }.joined(separator: ";")
    let canonicalRequest = [
      method,
      canonicalURI,
      canonicalQuery,
      canonicalHeaders,
      signedHeaders,
      payloadHash
    ].joined(separator: "\n")

    let scope = "\(dateStamp)/\(region)/\(service)/aws4_request"
    let stringToSign = [
      "AWS4-HMAC-SHA256",
      amzDate,
      scope,
      Self.sha256Hex(Data(canonicalRequest.utf8))
    ].joined(separator: "\n")

    let kDate = Self.hmacSHA256(key: Data(("AWS4" + config.secretKey).utf8), msg: dateStamp)
    let kRegion = Self.hmacSHA256(key: kDate, msg: region)
    let kService = Self.hmacSHA256(key: kRegion, msg: service)
    let kSigning = Self.hmacSHA256(key: kService, msg: "aws4_request")
    let signature = Self.hex(Self.hmacSHA256(key: kSigning, msg: stringToSign))

    let authHeader = "AWS4-HMAC-SHA256 Credential=\(config.accessKey)/\(scope), SignedHeaders=\(signedHeaders), Signature=\(signature)"

    var req = URLRequest(url: url)
    req.httpMethod = method
    req.timeoutInterval = 30
    req.setValue(hostHeader, forHTTPHeaderField: "Host")
    req.setValue(payloadHash, forHTTPHeaderField: "x-amz-content-sha256")
    req.setValue(amzDate, forHTTPHeaderField: "x-amz-date")
    req.setValue(authHeader, forHTTPHeaderField: "Authorization")
    if let ct = contentType {
      req.setValue(ct, forHTTPHeaderField: "Content-Type")
    }
    if !body.isEmpty {
      req.httpBody = body
    }
    return req
  }

  private func executeSync(_ req: URLRequest) throws -> (Data, Int) {
    let sem = DispatchSemaphore(value: 0)
    let lock = NSLock()
    var outData = Data()
    var outStatus = 0
    var outError: Error?

    let task = URLSession.shared.dataTask(with: req) { data, resp, err in
      lock.lock()
      if let data { outData = data }
      if let http = resp as? HTTPURLResponse { outStatus = http.statusCode }
      outError = err
      lock.unlock()
      sem.signal()
    }
    task.resume()
    if sem.wait(timeout: .now() + 35) == .timedOut {
      task.cancel()
      throw NSError(domain: "R2", code: -1001, userInfo: [NSLocalizedDescriptionKey: "连接 R2 超时（35 秒），请检查网络或 Endpoint 地址"])
    }
    lock.lock()
    defer { lock.unlock() }
    if let err = outError { throw err }
    return (outData, outStatus)
  }

  func putObject(key: String, data: Data, contentType: String) throws {
    let req = try buildSignedRequest(method: "PUT", key: key, body: data, contentType: contentType)
    let (respData, status) = try executeSync(req)
    guard (200...299).contains(status) else {
      let bodyStr = String(data: respData, encoding: .utf8) ?? ""
      throw NSError(domain: "R2", code: status, userInfo: [NSLocalizedDescriptionKey: "上传 \(key) 失败 (HTTP \(status)): \(bodyStr.prefix(160))"])
    }
  }

  func getObject(key: String) throws -> Data {
    let req = try buildSignedRequest(method: "GET", key: key)
    let (respData, status) = try executeSync(req)
    guard (200...299).contains(status) else {
      throw NSError(domain: "R2", code: status, userInfo: [NSLocalizedDescriptionKey: "下载 \(key) 失败 (HTTP \(status))"])
    }
    return respData
  }

  func listObjects(prefix: String = "yuanzi/") throws -> [R2ObjectInfo] {
    let req = try buildSignedRequest(method: "GET", queryItems: [("list-type", "2"), ("prefix", prefix)])
    let (respData, status) = try executeSync(req)
    guard (200...299).contains(status) else {
      let bodyStr = String(data: respData, encoding: .utf8) ?? ""
      throw NSError(domain: "R2", code: status, userInfo: [NSLocalizedDescriptionKey: "连接 R2 失败 (HTTP \(status)): \(bodyStr.prefix(180))"])
    }
    return parseListXML(respData)
  }

  private func parseListXML(_ data: Data) -> [R2ObjectInfo] {
    let parser = R2ListXMLParser()
    let xp = XMLParser(data: data)
    xp.delegate = parser
    xp.parse()
    return parser.items
  }
}

private final class R2ListXMLParser: NSObject, XMLParserDelegate {
  var items: [R2ObjectInfo] = []
  private var inContents = false
  private var currentTag = ""
  private var key = ""
  private var sizeStr = ""
  private var lastMod = ""

  func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
    if elementName == "Contents" {
      inContents = true
      key = ""; sizeStr = ""; lastMod = ""
    } else if inContents {
      currentTag = elementName
    }
  }

  func parser(_ parser: XMLParser, foundCharacters string: String) {
    guard inContents else { return }
    switch currentTag {
    case "Key": key += string
    case "Size": sizeStr += string
    case "LastModified": lastMod += string
    default: break
    }
  }

  func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
    if elementName == "Contents" {
      inContents = false
      let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
      let sz = Int64(sizeStr.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
      let lm = lastMod.trimmingCharacters(in: .whitespacesAndNewlines)
      if !k.isEmpty {
        items.append(R2ObjectInfo(key: k, size: sz, lastModified: lm))
      }
    }
    currentTag = ""
  }
}
