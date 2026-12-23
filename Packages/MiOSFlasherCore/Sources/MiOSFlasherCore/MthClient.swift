import Foundation

/// Theme service (MTH1) on TCP/UDP 16869: catalog listing, `.ntm` upload,
/// slot activation and slot deletion.
public final class MthClient {
    public static let magic: UInt32 = 0x3148_544D   // "MTH1"
    public static let maxSlots = 8
    public static let chunkBytes = 384
    public static let builtinSlot = 255
    public static let defaultPort = 16869
    /// Retry budgets mirrored from the Android implementation.
    public static let maxChunkCrcRetries = 5     // 分片校验重试
    public static let maxLinkAttempts = 6        // 链路波动断点续传
    public static let maxReconcileAttempts = 2   // 重新对齐上传会话
    public static let maxFullCrcAttempts = 2     // 整包 CRC 重试（整包重传）
    public static let maxCatalogAttempts = 3     // UDP 分页目录尝试次数
    /// FS_DELETE 的 systemToken 槽位字节（对齐 Android MTH_FS_DELETE_SYS_TOKEN）。
    public static let fsDeleteSysToken = 165
    public static let fsTagSystem = 0
    public static let fsTagMiosProtected = 1
    public static let fsTagMiosOrphan = 2
    public static let fsTagMiosExtra = 3

    public enum Op: UInt8 {
        case hello = 1
        case list = 2
        case begin = 16
        case data = 17
        case commit = 18
        case abort = 19
        case select = 32
        case delete = 33
        case fsStat = 48
        case fsList = 49
        case fsDelete = 50
    }

    public struct SlotInfo: Identifiable {
        public let slot: Int
        public let used: Bool
        public let flags: Int
        public let size: Int
        public let crc32: UInt32
        public let slug: String
        public let title: String
        public var id: Int { slot }
        public var isBuiltin: Bool { slot == MthClient.builtinSlot }
    }

    public struct Catalog {
        public let activeSlot: Int
        public let activeState: Int
        public let seq: UInt32
        public let maxThemeBytes: Int
        public let slots: [SlotInfo]
    }

    public struct SelectResult {
        public let activeSlot: Int
        public let seq: UInt32
    }

    /// `/data` 分区容量统计（FS_STAT = 48）。
    public struct FsStat {
        public let totalBytes: UInt32
        public let freeBytes: UInt32
        public let usedBytes: UInt32
        public let miosBytes: UInt32
        public let orphanBytes: UInt32
        public let blockSize: Int
        public let miosFiles: Int
        public let orphanFiles: Int
        public let reclaimedBytes: UInt32
        public let reclaimedFiles: Int
    }

    /// `/data` 目录项（FS_LIST = 49）。`tag`：0 系统/原厂（只读保护），1 MiOS 保护，2 残留，3 额外。
    public struct FsEntry: Identifiable {
        public let name: String
        public let fullPath: String
        public let size: UInt32
        public let isDir: Bool
        public let tag: Int
        public var id: String { fullPath }
        public var isSystemProtected: Bool { tag == MthClient.fsTagSystem }
    }

    public struct CatalogSnapshot {
        public let catalog: Catalog
        public let fsStat: FsStat?
    }

    public typealias ProgressHandler = (_ offset: Int, _ total: Int, _ message: String) -> Void

    private var channel: RpcChannel
    private var reqSeq: UInt32

    /// Opens a fresh transport (UDP first, TCP fallback) when the link drops
    /// mid-upload, so `upload` can resume instead of failing the whole theme.
    public var channelFactory: (() throws -> RpcChannel)?

    public init(channel: RpcChannel) {
        self.channel = channel
        let seed = UInt32.random(in: 1000...50_000)
        self.reqSeq = seed
    }

    public var transportLabel: String { channel.label }

    public func close() { channel.close() }

    // MARK: - packets

    public func buildPacket(op: Op,
                            slot: Int,
                            reqId: UInt32,
                            offset: Int,
                            length: Int,
                            crc32: UInt32,
                            payload: [UInt8]) -> [UInt8] {
        var packet = LE.u32(Int(MthClient.magic))
        packet.append(1)                      // version
        packet.append(op.rawValue)
        packet.append(UInt8(slot & 0xFF))
        packet.append(0)                      // status (requests always 0)
        packet.append(contentsOf: LE.u32(Int(reqId)))
        packet.append(contentsOf: LE.u32(offset))
        packet.append(contentsOf: LE.u32(length))
        packet.append(contentsOf: LE.u32(Int(crc32)))
        packet.append(contentsOf: payload)
        return packet
    }

    private func nextReqId() -> UInt32 {
        reqSeq &+= 1
        return reqSeq
    }

    @discardableResult
    private func rpc(_ op: Op,
                     slot: Int,
                     offset: Int = 0,
                     length: Int = 0,
                     crc32: UInt32 = 0,
                     payload: [UInt8] = [],
                     timeout: TimeInterval? = nil) throws -> [UInt8] {
        let reqId = nextReqId()
        let packet = buildPacket(op: op, slot: slot, reqId: reqId, offset: offset, length: length, crc32: crc32, payload: payload)
        let effectiveTimeout = timeout ?? (MthHeader.isFlashOp(op.rawValue) ? 14.0 : 3.0)
        // 通道负责丢弃不匹配包并在截止时间内重试（UDP 5 次 / TCP 排空错位帧），
        // 与 Android 的 udpExchangeWithReqId 行为一致；这里不再整体重发，
        // 否则会在车机已处理请求时制造重复包并加剧流错位。
        let response = try channel.exchange(packet, timeout: effectiveTimeout, expectingOp: op.rawValue, reqId: reqId)
        return try validate(response, op: op, reqId: reqId)
    }

    private func validate(_ response: [UInt8], op: Op, reqId: UInt32) throws -> [UInt8] {
        guard response.count >= 24 else {
            throw NinebotError.transport("响应长度不足 (\(response.count) B)")
        }
        let magic = response.u32le(at: 0)
        let version = Int(response[4])
        let responseOp = Int(response[5])
        let status = Int(response[7])
        let responseReqId = response.u32le(at: 8)
        guard magic == MthClient.magic, version == 1, responseOp == (Int(op.rawValue) | 0x80), responseReqId == reqId else {
            throw NinebotError.transport(String(format: "响应包头校验不匹配 (magic=0x%08X, ver=%d, op=0x%02X, st=%d, req=%u/%u)",
                                                magic, version, responseOp, status, responseReqId, reqId))
        }
        if status != 0 {
            throw MthStatusError(status: status,
                                 responseSlot: Int(response[6]),
                                 responseOffset: Int(response.i32le(at: 12)))
        }
        return response
    }

    // MARK: - operations

    public struct Hello {
        public let maxThemeBytes: Int
        public let abiVersion: Int
    }

    /// `timeout` is the overall budget handed to the transport; the probe in
    /// `openSession` passes a short value so an unreachable UDP port falls
    /// back to TCP quickly.
    public func hello(timeout: TimeInterval? = nil) throws -> Hello {
        let response = try rpc(.hello, slot: 0, timeout: timeout)
        return Hello(maxThemeBytes: Int(response.u32le(at: 12)), abiVersion: Int(response.i32le(at: 16)))
    }

    public func catalog() throws -> Catalog {
        let helloInfo = try hello()
        let listResponse = try listResponse()
        guard listResponse.count >= 536, Int(listResponse.i32le(at: 16)) >= 512 else {
            throw NinebotError.transport("车机目录返回长度异常 (\(listResponse.count) B)")
        }
        let activeSlot = Int(listResponse[6])
        let activeState = Int(listResponse.i32le(at: 12)) & 0xFF
        let seq = listResponse.u32le(at: 20)
        var slots = [SlotInfo]()
        for index in 0..<MthClient.maxSlots {
            let base = index * 64 + 24
            let used = Int(listResponse[base]) != 0
            let flags = Int(listResponse[base + 1])
            let size = Int(listResponse.i32le(at: base + 4))
            let crc = listResponse.u32le(at: base + 8)
            let slug = MthClient.boundedCString(listResponse.slice((base + 12)..<(base + 32))) ?? ""
            let titleRaw = MthClient.boundedCString(listResponse.slice((base + 32)..<(base + 64)))
            let title = (titleRaw == nil || titleRaw!.isEmpty) ? "slot_\(index)" : titleRaw!
            slots.append(SlotInfo(slot: index, used: used, flags: flags, size: size, crc32: crc, slug: slug, title: title))
        }
        return Catalog(activeSlot: activeSlot, activeState: activeState, seq: seq, maxThemeBytes: helloInfo.maxThemeBytes, slots: slots)
    }

    /// UDP transports only carry 256-byte catalog pages, so mirror the Android
    /// paging/merge behaviour (3 attempts, then a TCP session fallback).
    private func listResponse() throws -> [UInt8] {
        if channel.label.hasPrefix("TCP") {
            return try rpc(.list, slot: 0)
        }
        var lastError: Error?
        for _ in 0..<MthClient.maxCatalogAttempts {
            do {
                return try pagedListResponse()
            } catch {
                lastError = error
            }
        }
        if let factory = channelFactory {
            let fallback = try factory()
            defer { fallback.close() }
            let packet = buildPacket(op: .list, slot: 0, reqId: nextReqId(), offset: 0, length: 0, crc32: 0, payload: [])
            let reqId = packet.u32le(at: 8)
            let response = try fallback.exchange(packet, timeout: 8.0, expectingOp: MthClient.Op.list.rawValue, reqId: reqId)
            return try validate(response, op: .list, reqId: reqId)
        }
        throw lastError ?? NinebotError.transport("读取车机目录失败")
    }

    private func pagedListResponse() throws -> [UInt8] {
        let page0 = try rpc(.list, slot: 0, offset: 0, length: 4)
        if page0.count >= 536, Int(page0.i32le(at: 16)) >= 512 {
            return page0
        }
        let page1 = try rpc(.list, slot: 0, offset: 4, length: 4)
        guard page0.count >= 280, page1.count >= 280,
              Int(page0.i32le(at: 16)) == 256, Int(page1.i32le(at: 16)) == 256,
              page0.u32le(at: 20) == page1.u32le(at: 20),
              page0[6] == page1[6],
              page0.i32le(at: 12) == page1.i32le(at: 12) else {
            throw NinebotError.transport("UDP 分页目录返回长度异常 (\(page0.count)/\(page1.count) B)")
        }
        var merged = [UInt8](repeating: 0, count: 536)
        for index in 0..<24 { merged[index] = page1[index] }
        let length512 = LE.u32(512)
        for index in 0..<4 { merged[16 + index] = length512[index] }
        merged.replaceSubrange(24..<280, with: page0[24..<280])
        merged.replaceSubrange(280..<536, with: page1[24..<280])
        return merged
    }

    /// Uploads a validated `.ntm` package; returns the slot the dashboard
    /// committed. Mirrors the Android BEGIN/DATA…/COMMIT sequence, including
    /// its resilience budget: per-chunk CRC retries, link-drop resume from the
    /// last acknowledged offset, session re-alignment, whole-package re-upload
    /// when the dashboard rejects the final CRC, and an indeterminate-commit
    /// error (instead of a blind ABORT) when the link dies during COMMIT.
    public func upload(_ package: NtmPackage,
                       data: [UInt8],
                       autoActivate: Bool,
                       progress: ProgressHandler? = nil) throws -> Int {
        let helloInfo = try hello()
        guard helloInfo.abiVersion == 1 else {
            throw NinebotError.transport("车机 NTM ABI 版本不兼容: \(helloInfo.abiVersion)")
        }
        if helloInfo.maxThemeBytes > 0 && package.totalBytes > helloInfo.maxThemeBytes {
            throw NinebotError.validation("主题大小 (\(package.totalBytes) B) 超过车机上限 (\(helloInfo.maxThemeBytes) B)")
        }

        var slot = -1
        var offset = 0
        var linkAttempts = 0
        var reconcileAttempts = 0
        var crcRetries = 0
        var fullCrcAttempts = 0

        func begin() throws -> Int {
            let response = try rpc(.begin,
                                   slot: autoActivate ? 1 : 0,
                                   offset: 0,
                                   length: package.totalBytes,
                                   crc32: package.fullCrc32,
                                   payload: package.slugBytes20)
            let assigned = Int(response[6])
            guard assigned >= 0 && assigned < MthClient.maxSlots else {
                throw NinebotError.transport("车机分配槽位异常: slot=\(assigned)")
            }
            return assigned
        }

        func reconnect(_ reason: String) throws {
            guard let factory = channelFactory else {
                throw NinebotError.transport(reason)
            }
            channel.close()
            channel = try factory()
            linkAttempts += 1
            progress?(offset, package.totalBytes, "链路波动，自动断点续传 (\(linkAttempts)/\(MthClient.maxLinkAttempts))...")
        }

        do {
            slot = try begin()
            progress?(0, package.totalBytes, "车机分配槽位 #\(slot)，开始上传...")

            while offset < package.totalBytes {
                let length = Swift.min(MthClient.chunkBytes, package.totalBytes - offset)
                let chunk = Array(data[offset..<(offset + length)])
                let chunkCrc = CRC32.checksum(chunk)
                do {
                    let response = try rpc(.data,
                                           slot: slot,
                                           offset: offset,
                                           length: length,
                                           crc32: chunkCrc,
                                           payload: chunk)
                    let responseSlot = Int(response[6])
                    guard responseSlot == slot else {
                        throw NinebotError.transport("车机数据应答槽位不一致 (期望 \(slot), 实际 \(responseSlot))")
                    }
                    let nextOffset = Int(response.i32le(at: 12))
                    guard nextOffset == offset + length else {
                        throw NinebotError.transport("分片确认偏移不一致 (\(nextOffset) != \(offset + length))")
                    }
                    offset = nextOffset
                    crcRetries = 0
                    progress?(offset, package.totalBytes, "已上传 \(offset)/\(package.totalBytes) B")
                } catch let status as MthStatusError where status.mthStatus == .crc {
                    crcRetries += 1
                    guard crcRetries <= MthClient.maxChunkCrcRetries else { throw status }
                    progress?(offset, package.totalBytes, "分片校验重试 (\(crcRetries)/\(MthClient.maxChunkCrcRetries))...")
                } catch let status as MthStatusError {
                    // 车机丢了上传会话（例如重连后槽位失效）：重新 BEGIN 并整包重来
                    guard reconcileAttempts < MthClient.maxReconcileAttempts else { throw status }
                    reconcileAttempts += 1
                    progress?(0, package.totalBytes, "重新对齐上传会话 (\(reconcileAttempts)/\(MthClient.maxReconcileAttempts))...")
                    slot = try begin()
                    offset = 0
                    crcRetries = 0
                } catch {
                    // 传输层异常：重连后从已确认偏移继续
                    guard linkAttempts < MthClient.maxLinkAttempts else { throw error }
                    try reconnect(error.localizedDescription)
                }
            }

            progress?(package.totalBytes, package.totalBytes, "写入 Flash 并执行整包 CRC32 校验...")
            let commitResponse: [UInt8]
            do {
                commitResponse = try rpc(.commit,
                                         slot: slot,
                                         offset: 0,
                                         length: 0,
                                         crc32: package.fullCrc32)
            } catch let status as MthStatusError where status.mthStatus == .crc {
                guard fullCrcAttempts < MthClient.maxFullCrcAttempts else { throw status }
                fullCrcAttempts += 1
                progress?(0, package.totalBytes, "整包 CRC 校验重试，重新上传 (\(fullCrcAttempts)/\(MthClient.maxFullCrcAttempts))...")
                return try upload(package, data: data, autoActivate: autoActivate, progress: progress)
            } catch let status as MthStatusError {
                throw status
            } catch {
                // 链路在 COMMIT 期间断开：槽位可能已写入 Flash，不能再发 ABORT
                throw MthIndeterminateCommitError(slot: slot)
            }

            let installed = Int(commitResponse.i32le(at: 12))
            let active = Int(commitResponse[6])
            guard installed == slot else {
                throw NinebotError.transport("车机提交槽位不一致 (期望=\(slot), installed=\(installed), active=\(active))")
            }
            if autoActivate && active != slot {
                throw NinebotError.transport("槽位已写入但未激活 (active=\(active))")
            }
            progress?(package.totalBytes, package.totalBytes, "槽位 #\(slot) 提交成功")
            return slot
        } catch {
            sendAbort(slot: Swift.max(0, slot))
            throw error
        }
    }

    public func select(slot: Int, expectedSeq: UInt32, expectedCrc: UInt32, enforceIdentity: Bool) throws -> SelectResult {
        let response = try rpc(.select,
                               slot: slot,
                               offset: enforceIdentity ? Int(expectedSeq) : 0,
                               length: enforceIdentity ? 1 : 0,
                               crc32: enforceIdentity ? expectedCrc : 0)
        return SelectResult(activeSlot: Int(response[6]), seq: response.u32le(at: 20))
    }

    public func delete(slot: Int, expectedSeq: UInt32, expectedCrc: UInt32, enforceIdentity: Bool) throws {
        _ = try rpc(.delete,
                    slot: slot,
                    offset: enforceIdentity ? Int(expectedSeq) : 0,
                    length: enforceIdentity ? 1 : 0,
                    crc32: enforceIdentity ? expectedCrc : 0)
    }

    // MARK: - /data filesystem (v1.6.4+)

    /// Reads `/data` capacity stats. `enforce == false` returns nil when the
    /// dashboard firmware predates the FS_STAT opcode (status=1); `enforce == true`
    /// also triggers orphan/`stage.tmp` reclaim on the dashboard side and throws
    /// when unsupported.
    public func fsStat(enforce: Bool = false) throws -> FsStat? {
        do {
            return try rpcFsStat(enforce: enforce)
        } catch let status as MthStatusError {
            if status.status == 1 {
                if !enforce { return nil }
                throw NinebotError.transport("当前车机固件不支持 /data 容量与残留清理接口，请先升级至本版最新 mios-tft 固件")
            }
            throw status
        }
    }

    private func rpcFsStat(enforce: Bool) throws -> FsStat {
        let response = try rpc(.fsStat, slot: enforce ? 1 : 0)
        guard response.count >= 48, Int(response.i32le(at: 16)) >= 24 else {
            throw NinebotError.transport("/data 分区统计返回长度异常 (\(response.count) B)")
        }
        return FsStat(totalBytes: response.u32le(at: 24),
                      freeBytes: response.u32le(at: 28),
                      usedBytes: response.u32le(at: 32),
                      miosBytes: response.u32le(at: 36),
                      orphanBytes: response.u32le(at: 40),
                      blockSize: response.u16le(at: 44),
                      miosFiles: Int(response[46]),
                      orphanFiles: Int(response[47]),
                      reclaimedBytes: enforce ? response.u32le(at: 12) : 0,
                      reclaimedFiles: enforce ? Int(response[6]) : 0)
    }

    /// Lists a directory under `/data` (paginated, up to 4 entries per page).
    public func listFsDir(_ path: String) throws -> [FsEntry] {
        let normalized = try MthClient.normalizeDataPath(path, allowRoot: true)
        let payload = MthClient.cStringBytes(normalized)
        var entries: [FsEntry] = []
        var pageOffset = 0
        for _ in 0..<64 {
            let response: [UInt8]
            do {
                response = try rpc(.fsList, slot: 0, offset: pageOffset, length: 4, crc32: 0, payload: payload)
            } catch let status as MthStatusError where status.status == 1 {
                throw NinebotError.transport("无法打开目录 \(normalized)（路径不存在，或当前车机固件尚未升级至支持 /data 文件管理的最新版本）")
            }
            let more = Int(response[6])
            let count = Int(response.i32le(at: 12))
            let payloadLength = Int(response.i32le(at: 16))
            guard count >= 0, count <= 4, payloadLength >= count * 72, response.count >= count * 72 + 24 else {
                throw NinebotError.transport("目录分页返回异常 (cnt=\(count), len=\(response.count))")
            }
            for index in 0..<count {
                let base = index * 72 + 24
                let size = response.u32le(at: base)
                let isDir = response[base + 4] != 0
                let tag = Int(response[base + 5])
                let name = MthClient.rawCString(response, base + 8, 64)
                if name.isEmpty || name == "." || name == ".." { continue }
                let fullPath = normalized == "/data" ? "/data/\(name)" : "\(normalized)/\(name)"
                entries.append(FsEntry(name: name, fullPath: fullPath, size: size, isDir: isDir, tag: tag))
            }
            if count == 0 || more == 0 { break }
            pageOffset += count
        }
        entries.sort(by: MthClient.fsEntryOrder)
        return entries
    }

    private static func fsEntryOrder(_ a: FsEntry, _ b: FsEntry) -> Bool {
        if a.isDir != b.isDir { return a.isDir }
        if a.isDir {
            let aMios = a.fullPath == "/data/mios"
            let bMios = b.fullPath == "/data/mios"
            if aMios != bMios { return aMios }
        }
        let ordered = a.name.caseInsensitiveCompare(b.name)
        if ordered != .orderedSame { return ordered == .orderedAscending }
        return a.name < b.name
    }

    /// Deletes a file / empty directory under `/data` (FS_DELETE = 50).
    public func deleteFsEntry(_ path: String, systemToken: Bool = false) throws -> UInt32 {
        let normalized = try MthClient.normalizeDataPath(path, allowRoot: false)
        if normalized == "/data/mios" {
            throw NinebotError.validation("禁止删除 /data/mios 主题根目录")
        }
        let payload = MthClient.cStringBytes(normalized)
        do {
            let response = try rpc(.fsDelete,
                                   slot: systemToken ? MthClient.fsDeleteSysToken : 0,
                                   crc32: 0,
                                   payload: payload)
            return response.u32le(at: 12)
        } catch let status as MthStatusError {
            if status.status == 1 {
                throw NinebotError.transport("车机拒绝删除 \(normalized)（使用中的 MiOS 槽位/目录文件受防呆保护，或文件已不存在）")
            }
            if status.status == 4 {
                throw NinebotError.transport("删除 \(normalized) 失败（若为文件夹，仅支持删除空文件夹；否则为 /data 分区读写错误）")
            }
            throw status
        }
    }

    static func normalizeDataPath(_ path: String?, allowRoot: Bool) throws -> String {
        guard let raw = path else {
            if allowRoot { return "/data" }
            throw NinebotError.validation("路径不能为空")
        }
        var p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while p.count > 5 && p.hasSuffix("/") { p.removeLast() }
        if p == "/data" {
            if !allowRoot { throw NinebotError.validation("禁止操作 /data 根目录") }
            return p
        }
        guard p.hasPrefix("/data/"),
              !p.contains("//"),
              !p.contains("/../"),
              !p.hasSuffix("/.."),
              !p.contains("/./"),
              !p.hasSuffix("/.") else {
            throw NinebotError.validation("仅允许访问 /data 分区下的合法路径: \(raw)")
        }
        return p
    }

    static func cStringBytes(_ text: String) -> [UInt8] {
        Array(text.utf8) + [0]
    }

    static func rawCString(_ bytes: [UInt8], _ offset: Int, _ maxLength: Int) -> String {
        let limit = Swift.min(bytes.count, offset + maxLength)
        var end = offset
        while end < limit && bytes[end] != 0 { end += 1 }
        if end <= offset { return "" }
        return String(decoding: bytes[offset..<end], as: UTF8.self)
    }

    public func sendAbort(slot: Int) {
        let packet = buildPacket(op: .abort, slot: slot, reqId: nextReqId(), offset: 0, length: 0, crc32: 0, payload: [])
        _ = try? channel.exchange(packet, timeout: 1.0)
    }

    private static func boundedCString(_ bytes: [UInt8]) -> String? {
        guard let end = bytes.firstIndex(of: 0) else { return nil }
        return String(decoding: bytes[0..<end], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
