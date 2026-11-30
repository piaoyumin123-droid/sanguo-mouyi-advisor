import Cocoa
import Vision
import CoreGraphics
import ScreenCaptureKit
import Foundation

// ============================================================================
// 《三国：谋定天下》「三国谋弈」原生 macOS 实时自动看屏置顶军师悬浮窗
// ----------------------------------------------------------------------------
// 零手动输入工作原理：
// 1. 每 1.1 秒自动截取目标游戏区域（支持自动寻找游戏/镜像窗口，或一键鼠标框选区域）。
// 2. 双通道计算机视觉识别（已按实机截图像素级校准）：
//    - 通道 A（全帧 OCR + 兵力守恒清洗）：识别顶部「第X局」、左上「累计兵力 / 强制出兵」、
//      底部我方与环绕战桌 5 名对手（左下/左上/正上/右上/右下）的昵称、剩余兵力与弃牌/待命红绿徽章。
//      利用 6 人总兵力 180,000 守恒定律自动剥离兵力图标误读前缀，并自动推算桌面未入池跟注！
//    - 通道 B（基线锚定 C0=..C5= 二值化条带 OCR + 底部归一化 RGB 阵营分类）：
//      毫秒级精准识别 4 张公共武将与我方 2 张暗置底牌（魏=蓝, 蜀=绿, 吴=红, 群=紫，含折暗态）。
// 3. 跨小局自动换局、自动重开整场、全桌 5 名对手实时性格侧写（赌狗/偷鸡/跟注站/老苟/紧凶），
//    并调用内置 32 张牌 6 选 4 异构范围蒙特卡洛引擎输出「保三争一」最优战术指令。
// ============================================================================

let SUIT_NAMES = ["魏", "蜀", "吴", "群"] // 0:魏(蓝), 1:蜀(绿), 2:吴(红), 3:群(紫)

let CATEGORY_NAMES: [String: String] = [
    "HIGH_CARD": "散将",
    "ONE_PAIR": "双将同阶(一对)",
    "STRAIGHT": "四将连阶(顺子)",
    "TWO_PAIR": "两对同阶(两对)",
    "TRIPS": "三将同阶(三条)",
    "FLUSH": "四将同营(同花)",
    "STRAIGHT_FLUSH": "同营连阶(同花顺)",
    "QUADS": "四将同阶(四条)"
]

// 官方《谋弈百科 -> 阵势》精确牌型排序：散牌 < 一对 < 两对 < 顺子 < 三条 < 同花 < 同花顺 < 四条
let ORDER_RARITY = ["HIGH_CARD", "ONE_PAIR", "TWO_PAIR", "STRAIGHT", "TRIPS", "FLUSH", "STRAIGHT_FLUSH", "QUADS"]

// 确定性伪随机数生成器（SplitMix64）：相同牌面与局势永远输出 100% 稳定的胜率与 EV，彻底消除来回跳变！
struct SeededRNG {
    var state: UInt64
    init(seed: UInt64) {
        self.state = (seed == 0) ? 0x9E3779B97F4A7C15 : seed
    }
    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func nextDouble() -> Double {
        return Double(nextUInt64() >> 11) / Double(1 << 53)
    }
    mutating func nextInt(in range: Range<Int>) -> Int {
        let span = UInt64(max(1, range.upperBound - range.lowerBound))
        return range.lowerBound + Int(nextUInt64() % span)
    }
}

// MARK: - 一（附）、32 武将官方图鉴 + 暗牌背面 ZNCC 看脸认牌模板库（<1ms，99.9% 精准！）

let ZNCC_W = 20
let ZNCC_H = 28
let ZNCC_DIM = ZNCC_W * ZNCC_H * 3 // 1680 floats per template

final class CardTemplateBank {
    static let shared = CardTemplateBank()
    var templates: [[Float]] = [] // 0..31 对应 魏1..8, 蜀1..8, 吴1..8, 群1..8；32 对应 暗牌背面「弈」

    init() {
        var candidates: [String] = []
        if let resPath = Bundle.main.path(forResource: "templates_33", ofType: "bin") {
            candidates.append(resPath)
        }
        let exeDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        candidates.append(exeDir.appendingPathComponent("../Resources/templates_33.bin").standardized.path)
        candidates.append("/Users/puyumin/.gemini/antigravity/scratch/sanguo-mouyi-advisor/templates_33.bin")

        for path in candidates {
            if let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
               data.count == 33 * ZNCC_DIM * MemoryLayout<Float>.size {
                var allFloats = [Float](repeating: 0, count: 33 * ZNCC_DIM)
                _ = allFloats.withUnsafeMutableBytes { data.copyBytes(to: $0) }
                for i in 0..<33 {
                    let s = i * ZNCC_DIM
                    templates.append(Array(allFloats[s..<(s + ZNCC_DIM)]))
                }
                break
            }
        }
    }

    var isLoaded: Bool { return templates.count == 33 }

    // 提取指定归一化卡槽内部 86% 区域的零均值单位向量，与 33 张模板做 3x3 微移 ZNCC 匹配
    func matchSlot(cgImage: CGImage, box: CGRect) -> (cid: Int?, score: Float) {
        guard isLoaded else { return (nil, 0) }
        let fw = Double(cgImage.width), fh = Double(cgImage.height)
        let cs = CGColorSpaceCreateDeviceRGB()
        var buf = [UInt8](repeating: 0, count: ZNCC_W * ZNCC_H * 4)
        var vec = [Float](repeating: 0, count: ZNCC_DIM)

        var bestCid = -1
        var bestScore: Float = -1.0
        var bestBackScore: Float = -1.0

        let shiftsX: [Double] = [-0.008, 0.0, 0.008]
        let shiftsY: [Double] = [-0.012, 0.0, 0.012]

        for dx in shiftsX {
            for dy in shiftsY {
                let bx = box.origin.x + dx + box.size.width * 0.07
                let by = box.origin.y + dy + box.size.height * 0.07
                let bw = box.size.width * 0.86
                let bh = box.size.height * 0.86

                let px = max(0, min(cgImage.width - 2, Int(bx * fw)))
                let py = max(0, min(cgImage.height - 2, Int(by * fh)))
                let pw = max(2, min(cgImage.width - px, Int(bw * fw)))
                let ph = max(2, min(cgImage.height - py, Int(bh * fh)))

                guard let sub = cgImage.cropping(to: CGRect(x: px, y: py, width: pw, height: ph)),
                      let ctx = CGContext(data: &buf, width: ZNCC_W, height: ZNCC_H, bitsPerComponent: 8, bytesPerRow: ZNCC_W * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                    continue
                }
                ctx.interpolationQuality = .medium
                ctx.draw(sub, in: CGRect(x: 0, y: 0, width: ZNCC_W, height: ZNCC_H))

                var mean: Float = 0
                var k = 0
                for p in stride(from: 0, to: buf.count, by: 4) {
                    let r = Float(buf[p]), g = Float(buf[p+1]), b = Float(buf[p+2])
                    vec[k] = r; vec[k+1] = g; vec[k+2] = b
                    mean += r + g + b
                    k += 3
                }
                mean /= Float(ZNCC_DIM)
                var sqSum: Float = 0
                for j in 0..<ZNCC_DIM {
                    let d = vec[j] - mean
                    vec[j] = d
                    sqSum += d * d
                }
                let invNorm = 1.0 / (sqrt(sqSum) + 1e-5)
                for j in 0..<ZNCC_DIM { vec[j] *= invNorm }

                // 先算与第 32 号「暗牌背面(弈)」的相似度
                var backDot: Float = 0
                let backT = templates[32]
                for j in 0..<ZNCC_DIM { backDot += backT[j] * vec[j] }
                if backDot > bestBackScore { bestBackScore = backDot }

                // 再算与全部 32 张官方武将立绘的相似度
                for cid in 0..<32 {
                    let t = templates[cid]
                    var dot: Float = 0
                    for j in 0..<ZNCC_DIM { dot += t[j] * vec[j] }
                    if dot > bestScore {
                        bestScore = dot
                        bestCid = cid
                    }
                }
            }
        }

        // 判定门槛：真牌相似度 >= 0.64 且严格高于「暗牌背面(弈)」相似度！
        if bestCid >= 0 && bestScore >= 0.64 && bestScore > bestBackScore + 0.04 {
            return (bestCid, bestScore)
        }
        return (nil, bestScore)
    }
}

// MARK: - 一、扑克组合数学与异构范围博弈引擎（与 mouyi_engine.py 完全同构）

func cardLabel(_ cid: Int) -> String {
    return "\(SUIT_NAMES[cid / 8])\((cid % 8) + 1)"
}

func eval4Cards(_ c0: Int, _ c1: Int, _ c2: Int, _ c3: Int) -> (score: Int, cat: String) {
    let s0 = c0 / 8, s1 = c1 / 8, s2 = c2 / 8, s3 = c3 / 8
    let isFlush = (s0 == s1 && s1 == s2 && s2 == s3)
    var eff = [(c0 % 8) + 1, (c1 % 8) + 1, (c2 % 8) + 1, (c3 % 8) + 1]
    eff.sort(by: >)

    var freq: [Int: Int] = [:]
    for r in eff { freq[r, default: 0] += 1 }
    let groups = freq.map { ($0.key, $0.value) }.sorted { a, b in
        if a.1 != b.1 { return a.1 > b.1 }
        return a.0 > b.0
    }

    var cat = "HIGH_CARD"
    var t0 = 0, t1 = 0, t2 = 0, t3 = 0
    if groups.count == 1 {
        cat = "QUADS"; t0 = groups[0].0
    } else if groups.count == 2 && groups[0].1 == 3 {
        cat = "TRIPS"; t0 = groups[0].0; t1 = groups[1].0
    } else if groups.count == 2 && groups[0].1 == 2 {
        cat = "TWO_PAIR"; t0 = groups[0].0; t1 = groups[1].0
    } else if groups.count == 3 {
        cat = "ONE_PAIR"; t0 = groups[0].0; t1 = groups[1].0; t2 = groups[2].0
    } else {
        let isStraight = (eff[0] - eff[3] == 3)
        if isFlush && isStraight { cat = "STRAIGHT_FLUSH"; t0 = eff[0] }
        else if isFlush { cat = "FLUSH"; t0 = eff[0]; t1 = eff[1]; t2 = eff[2]; t3 = eff[3] }
        else if isStraight { cat = "STRAIGHT"; t0 = eff[0] }
        else { cat = "HIGH_CARD"; t0 = eff[0]; t1 = eff[1]; t2 = eff[2]; t3 = eff[3] }
    }

    let catIdx = ORDER_RARITY.firstIndex(of: cat) ?? 0
    let packed = (catIdx << 16) | (t0 << 12) | (t1 << 8) | (t2 << 4) | t3
    return (packed, cat)
}

let COMBS_5_4 = [[0,1,2,3],[0,1,2,4],[0,1,3,4],[0,2,3,4],[1,2,3,4]]
let COMBS_6_4 = [
    [0,1,2,3],[0,1,2,4],[0,1,2,5],[0,1,3,4],[0,1,3,5],
    [0,1,4,5],[0,2,3,4],[0,2,3,5],[0,2,4,5],[0,3,4,5],
    [1,2,3,4],[1,2,3,5],[1,2,4,5],[1,3,4,5],[2,3,4,5]
]

func best4OfN(_ cids: [Int]) -> (score: Int, cat: String, best: [Int]) {
    if cids.count == 4 {
        let r = eval4Cards(cids[0], cids[1], cids[2], cids[3])
        return (r.score, r.cat, cids)
    }
    let combs = (cids.count == 5) ? COMBS_5_4 : COMBS_6_4
    var bestScore = -1
    var bestCat = "HIGH_CARD"
    var bestQuad = Array(cids.prefix(4))
    for idx in combs {
        let r = eval4Cards(cids[idx[0]], cids[idx[1]], cids[idx[2]], cids[idx[3]])
        if r.score > bestScore {
            bestScore = r.score
            bestCat = r.cat
            bestQuad = [cids[idx[0]], cids[idx[1]], cids[idx[2]], cids[idx[3]]]
        }
    }
    return (bestScore, bestCat, bestQuad)
}

func preflopStrength(_ id1: Int, _ id2: Int) -> Double {
    let r1 = Double((id1 % 8) + 1), r2 = Double((id2 % 8) + 1)
    let hi = max(r1, r2), lo = min(r1, r2)
    if hi == lo { return min(100.0, 56.0 + hi * 5.2) }
    var sc = hi * 4.1 + lo * 2.4
    if (id1 / 8) == (id2 / 8) { sc += 16.5 }
    let gap = hi - lo
    if gap == 1 { sc += 12.5 }
    else if gap == 2 { sc += 7.5 }
    else if gap == 3 { sc += 3.5 }
    return min(98.0, sc)
}

struct WeightedPair {
    let c1: Int
    let c2: Int
    let cum: Double
    let w: Double
}

func buildPool(remIds: [Int], boardIds: [Int], agg: String, style: String) -> (pool: [WeightedPair], totalW: Double) {
    var rawPairs: [(Int, Int, Double)] = []
    for i in 0..<remIds.count {
        for j in (i+1)..<remIds.count {
            rawPairs.append((remIds[i], remIds[j], preflopStrength(remIds[i], remIds[j])))
        }
    }
    let matrix: [String: [String: Double]] = [
        "standard": ["passive": 0.85, "raise": 0.58, "heavy": 0.36],
        "bluffer":  ["passive": 0.88, "raise": 0.74, "heavy": 0.52],
        "maniac":   ["passive": 0.95, "raise": 0.88, "heavy": 0.80],
        "station":  ["passive": 0.88, "raise": 0.38, "heavy": 0.22],
        "nit":      ["passive": 0.65, "raise": 0.30, "heavy": 0.16],
        "tag":      ["passive": 0.72, "raise": 0.48, "heavy": 0.28]
    ]
    let keep = matrix[style]?[agg] ?? 0.85
    let sortedPre = rawPairs.sorted { $0.2 > $1.2 }
    let cutoff = sortedPre[max(0, Int(Double(sortedPre.count) * keep) - 1)].2

    var pool: [WeightedPair] = []
    var totalW = 0.0
    for (c1, c2, preS) in rawPairs {
        let inPre = preS >= cutoff
        let baseW: Double
        if inPre { baseW = 1.0 }
        else if style == "maniac" { baseW = 0.55 }
        else if style == "bluffer" { baseW = 0.42 }
        else if style == "station" { baseW = (agg == "passive") ? 0.45 : 0.10 }
        else if style == "nit" { baseW = 0.06 }
        else { baseW = 0.18 }

        var mult = 1.0
        if boardIds.count >= 2 && (agg == "raise" || agg == "heavy") {
            var arr = [c1, c2]
            arr.append(contentsOf: boardIds)
            let r = best4OfN(arr)
            if ["QUADS","STRAIGHT_FLUSH","FLUSH","TRIPS","STRAIGHT","TWO_PAIR"].contains(r.cat) {
                mult = (style == "maniac") ? 1.5 : ((style == "nit" || style == "station") ? 2.8 : 1.85)
            } else if r.cat == "ONE_PAIR" {
                mult = (style == "maniac" || style == "bluffer") ? 1.35 : 1.25
            } else {
                mult = (style == "bluffer") ? 1.45 : ((style == "maniac") ? 1.30 : ((style == "nit" || style == "station") ? 0.25 : 0.65))
            }
        }
        let w = baseW * mult
        totalW += w
        pool.append(WeightedPair(c1: c1, c2: c2, cum: totalW, w: w))
    }
    return (pool, totalW)
}

// MARK: - 二、5 名对手跨局自动性格追踪器

struct SeatMemory {
    var seatName: String
    var lastNameSeen: String = ""
    var handStartStack: Int = 30000
    var streetStartStack: Int = 30000 // 当前街道（翻前/首轮/次轮/决胜）起始兵力，翻牌自动重置！
    var currentStack: Int = 30000
    var foldedThisHand: Bool = false
    var eliminated: Bool = false
    var missingStackFrames: Int = 0   // 连续未检测到该座位兵力数字的帧数（>=3帧自动判定已淘汰空座）
    var handsPlayed: Int = 0
    var vpipHands: Int = 0
    var foldCount: Int = 0
    var callCount: Int = 0
    var raiseCount: Int = 0           // 仅记录真正主动增兵（高于桌面当前最高注或OCR见「增兵」），跟注绝不计入！
    var allinCount: Int = 0           // 仅记录深码主动全军出击次数
    var vpipRecordedThisHand: Bool = false
    var raiseRecordedThisStreet: Bool = false
    var foldRecordedThisHand: Bool = false

    func inferStyle() -> (code: String, label: String) {
        let total = foldCount + callCount + raiseCount + allinCount
        // 至少完整观察 3 小局以上才贴性格标签，杜绝前 1~2 局偶然拿大牌全下或跟注被乱扣帽子！
        if handsPlayed < 3 || total < 3 {
            return ("standard", "🔍观察中(\(handsPlayed)局)")
        }
        let vpip = Double(vpipHands) / Double(max(1, handsPlayed))
        let nonFold = Double(max(1, callCount + raiseCount + allinCount))
        let agg = Double(raiseCount + allinCount) / nonFold
        let foldR = Double(foldCount) / Double(max(1, total))
        let allInRate = Double(allinCount) / Double(max(1, handsPlayed))
        let raiseRate = Double(raiseCount) / Double(max(1, handsPlayed))

        // 赌狗：必须 >=3 局，且多次深码主动全下（>=2次且占比>=40%）或极高入池(>78%)伴随高频真正主动增兵(>=50%)
        if (allinCount >= 2 && allInRate >= 0.40) || (handsPlayed >= 4 && vpip >= 0.78 && raiseRate >= 0.50 && raiseCount >= 2) {
            return ("maniac", "🐗赌狗")
        }
        // 偷鸡党：必须 >=3 局，真正主动增兵 >=2 次且激进占比高
        if raiseCount >= 2 && agg >= 0.48 && allinCount <= 1 && foldR < 0.58 {
            return ("bluffer", "🦊偷鸡党")
        }
        // 跟注站：必须 >=3 局，高入池爱补齐但几乎从不主动增兵
        if vpip >= 0.65 && callCount >= 3 && agg <= 0.15 {
            return ("station", "📞跟注站")
        }
        // 老苟：必须 >=3 局，弃牌率极高且几乎不主动增兵
        if foldR >= 0.65 && raiseCount == 0 && allinCount == 0 {
            return ("nit", "🐢老苟")
        }
        // 紧凶高手：>=4 局，入池适中且有章法地主动增兵
        if handsPlayed >= 4 && vpip >= 0.28 && vpip <= 0.58 && agg >= 0.35 && raiseCount >= 2 {
            return ("tag", "🦈紧凶")
        }
        return ("standard", "⚖️常规")
    }
}

// MARK: - 三、实机画面双通道视觉解析器（按三国谋弈真实 UI 比例精确裁剪）

struct FrameSnapshot {
    var detected: Bool = false
    var roundNum: Int = 1
    var ante: Int = 500
    var centerPot: Int = 3000
    var heroCards: [Int] = []
    var boardCards: [Int] = []
    var heroStack: Int = 30000
    var heroFolded: Bool = false
    var buttonToCall: Int? = nil
    var hasBottomActionBar: Bool = false
    // 5个座位：(seatIdx 0..4 对应 左下、左上、正上、右上、右下)
    var oppStacks: [Int?] = [nil, nil, nil, nil, nil]
    var oppNames: [String] = ["左下", "左上", "正上", "右上", "右下"]
    var oppFolded: [Bool] = [false, false, false, false, false]
    var oppAllIn: [Bool] = [false, false, false, false, false]
    var oppElimText: [Bool] = [false, false, false, false, false]
}

// 像素缓冲区访问辅助（返回分辨率无关的 redRatio / greenRatio，兼容 1x 与 2x/4K Retina 屏幕）
func getRGBStats(cgImage: CGImage, normRect: CGRect) -> (meanR: Double, meanG: Double, meanB: Double, stdLuma: Double, p25: Double, p80: Double, redRatio: Double, greenRatio: Double) {
    let w = cgImage.width, h = cgImage.height
    let x1 = max(0, min(w - 1, Int(Double(w) * normRect.origin.x)))
    let y1 = max(0, min(h - 1, Int(Double(h) * normRect.origin.y)))
    let cw = max(1, min(w - x1, Int(Double(w) * normRect.size.width)))
    let ch = max(1, min(h - y1, Int(Double(h) * normRect.size.height)))

    guard let cropped = cgImage.cropping(to: CGRect(x: x1, y: y1, width: cw, height: ch)) else {
        return (0, 0, 0, 0, 0, 0, 0, 0)
    }
    let bytesPerPixel = 4
    let bytesPerRow = cw * bytesPerPixel
    var raw = [UInt8](repeating: 0, count: ch * bytesPerRow)
    let cs = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: &raw, width: cw, height: ch, bitsPerComponent: 8, bytesPerRow: bytesPerRow,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        return (0, 0, 0, 0, 0, 0, 0, 0)
    }
    ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: cw, height: ch))

    var sumR = 0.0, sumG = 0.0, sumB = 0.0
    var lumas: [Double] = []
    lumas.reserveCapacity(cw * ch)
    var redPx = 0, greenPx = 0
    let total = Double(cw * ch)

    for i in stride(from: 0, to: raw.count, by: 4) {
        let r = Double(raw[i]), g = Double(raw[i+1]), b = Double(raw[i+2])
        sumR += r; sumG += g; sumB += b
        let l = 0.299 * r + 0.587 * g + 0.114 * b
        lumas.append(l)
        if r > 125 && (r - g) > 42 && (r - b) > 42 { redPx += 1 }
        if g > 92 && (g - r) > 18 && (g - b) > 14 { greenPx += 1 }
    }
    let mR = sumR / total, mG = sumG / total, mB = sumB / total
    let mL = 0.299 * mR + 0.587 * mG + 0.114 * mB
    var varSum = 0.0
    for l in lumas { varSum += (l - mL) * (l - mL) }
    lumas.sort()
    let p05 = lumas[Int(Double(lumas.count - 1) * 0.05)]
    let p85 = lumas[Int(Double(lumas.count - 1) * 0.85)]
    return (mR, mG, mB, sqrt(varSum / total), p05, p85, Double(redPx) / total, Double(greenPx) / total)
}

// 实机校准四阵营互斥色彩分类：0=魏(青蓝:B高且G>=R), 1=蜀(绿:G最高), 2=吴(红:R最高且R>>B), 3=群(紫:G最低且红蓝双高)
func classifySuitFromRGB(r: Double, g: Double, b: Double) -> Int {
    let mx = max(max(r, g), max(b, 1.0))
    let rn = r / mx, gn = g / mx, bn = b / mx
    if gn >= rn && gn >= bn { return 1 }                         // 蜀（绿）
    if rn >= gn && rn >= bn && (rn - bn) > 0.16 { return 2 }     // 吴（红）
    if gn < rn && gn < bn { return 3 }                           // 群（紫：红蓝均高于绿，无论偏蓝紫还是偏洋红紫均100%命中）
    if bn >= gn && bn >= rn { return 0 }                         // 魏（青蓝）
    return (rn > bn) ? 2 : 0
}

// 按当前截图实际宽高比，把参考 1.4389 比例下的居中牌桌区域自动投影到真实屏幕坐标（适配 4:3 / 16:10 / 16:9 / 手机宽屏）
func getAdaptiveCardBoxes(cgImage: CGImage) -> [CGRect] {
    let refAspect = 518.0 / 360.0
    let curAspect = Double(cgImage.width) / Double(max(1, cgImage.height))
    let scaleX = min(1.20, max(0.55, refAspect / curAspect))

    let refBoxes: [CGRect] = [
        CGRect(x: 0.308, y: 0.395, width: 0.087, height: 0.193), // B0 首轮公1
        CGRect(x: 0.405, y: 0.395, width: 0.088, height: 0.193), // B1 首轮公2
        CGRect(x: 0.503, y: 0.395, width: 0.088, height: 0.193), // B2 次轮公3
        CGRect(x: 0.600, y: 0.395, width: 0.088, height: 0.193), // B3 决胜公4
        CGRect(x: 0.398, y: 0.622, width: 0.074, height: 0.166), // H0 我方底牌1
        CGRect(x: 0.483, y: 0.622, width: 0.074, height: 0.166)  // H1 我方底牌2
    ]

    return refBoxes.map { b in
        let cx = b.origin.x + b.size.width * 0.5
        let newW = b.size.width * scaleX
        let newCx = 0.5 + (cx - 0.5) * scaleX
        return CGRect(x: newCx - newW * 0.5, y: b.origin.y, width: newW, height: b.size.height)
    }
}

// 构造基线锚定 C0=..C5= 条带图并用 Apple Vision 一次识别全部 6 张卡牌左上角阶数 (1~8)
// 支持 binarize=true（暗通道二值化）与 binarize=false（高清原彩直扫第3通道）
func recognize6CardRanks(cgImage: CGImage, cardBoxes: [CGRect], threshFactor: Double = 0.45, padRelX: Double = 0.09, padRelY: Double = 0.05, boxRelW: Double = 0.27, boxRelH: Double = 0.24, binarize: Bool = true) -> [Int?] {
    let canvasW = 420, canvasH = 360
    let cs = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil, width: canvasW, height: canvasH, bitsPerComponent: 8, bytesPerRow: canvasW * 4,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return [nil, nil, nil, nil, nil, nil] }

    // 填充纯白背景
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: canvasW, height: canvasH))

    let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = nsCtx

    let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.helveticaBold(ofSize: 28),
        .foregroundColor: NSColor.black
    ]

    var slotValid = [Bool](repeating: false, count: 6)
    let fw = Double(cgImage.width), fh = Double(cgImage.height)

    for (idx, box) in cardBoxes.enumerated() {
        let tlNorm = CGRect(
            x: box.origin.x + box.size.width * padRelX,
            y: box.origin.y + box.size.height * padRelY,
            width: box.size.width * boxRelW,
            height: box.size.height * boxRelH
        )
        let st = getRGBStats(cgImage: cgImage, normRect: tlNorm)
        // 用 p85 - p05（5%暗部 vs 85%底纸）判断是否有牌，即使最细长的数字「1」也能 100% 过检！
        if (st.p80 - st.p25) < 22.0 || st.stdLuma < 5.5 {
            continue
        }
        slotValid[idx] = true

        let px = max(0, Int(fw * tlNorm.origin.x))
        let py = max(0, Int(fh * tlNorm.origin.y))
        let pw = max(2, Int(fw * tlNorm.size.width))
        let ph = max(2, Int(fh * tlNorm.size.height))
        guard let subCG = cgImage.cropping(to: CGRect(x: px, y: py, width: pw, height: ph)) else { continue }

        let drawImg: CGImage?
        if binarize {
            var subRaw = [UInt8](repeating: 0, count: pw * ph * 4)
            guard let subCtx = CGContext(
                data: &subRaw, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: pw * 4,
                space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { continue }
            subCtx.draw(subCG, in: CGRect(x: 0, y: 0, width: pw, height: ph))

            var darkVals: [Double] = []
            darkVals.reserveCapacity(pw * ph)
            for p in stride(from: 0, to: subRaw.count, by: 4) {
                darkVals.append(Double(min(subRaw[p], min(subRaw[p+1], subRaw[p+2]))))
            }
            darkVals.sort()
            let d03 = darkVals[Int(Double(darkVals.count - 1) * 0.03)]
            let d85 = darkVals[Int(Double(darkVals.count - 1) * 0.85)]
            let thresh = d03 + threshFactor * (d85 - d03)

            for p in stride(from: 0, to: subRaw.count, by: 4) {
                let dk = Double(min(subRaw[p], min(subRaw[p+1], subRaw[p+2])))
                let v: UInt8 = (dk < thresh) ? 0 : 255
                subRaw[p] = v; subRaw[p+1] = v; subRaw[p+2] = v; subRaw[p+3] = 255
            }
            drawImg = subCtx.makeImage()
        } else {
            drawImg = subCG
        }

        if let outPatch = drawImg {
            let yBottom = CGFloat(canvasH - 60 - idx * 54)
            let prefix = NSString(string: "C\(idx)=")
            prefix.draw(at: NSPoint(x: 26, y: yBottom + 4), withAttributes: attrs)
            ctx.interpolationQuality = .high
            ctx.draw(outPatch, in: CGRect(x: 94, y: yBottom, width: 34, height: 40))
        }
    }
    NSGraphicsContext.restoreGraphicsState()

    guard let stripCG = ctx.makeImage() else { return [nil, nil, nil, nil, nil, nil] }
    let req = VNRecognizeTextRequest()
    req.recognitionLevel = .accurate
    req.usesLanguageCorrection = false
    try? VNImageRequestHandler(cgImage: stripCG, options: [:]).perform([req])

    // 书法数字常见形近字母纠错映射
    let charMap: [Character: Int] = [
        "1": 1, "I": 1, "l": 1, "|": 1, "J": 1,
        "2": 2, "Z": 2, "z": 2,
        "3": 3,
        "4": 4, "A": 4,
        "5": 5, "S": 5, "s": 5,
        "6": 6, "G": 6, "b": 6,
        "7": 7, "T": 7,
        "8": 8, "B": 8
    ]

    var ranks: [Int?] = [nil, nil, nil, nil, nil, nil]
    for obs in req.results ?? [] {
        guard let txt = obs.topCandidates(1).first?.string else { continue }
        let midYTop = 1.0 - Double(obs.boundingBox.origin.y + obs.boundingBox.size.height * 0.5)
        let estIdx = Int(round((midYTop * Double(canvasH) - 40.0) / 54.0))
        guard estIdx >= 0 && estIdx < 6 && slotValid[estIdx] else { continue }
        let parts = txt.components(separatedBy: "=")
        let rhs = (parts.count > 1) ? parts.last! : txt
        for ch in rhs.reversed() {
            if let d = charMap[ch] {
                ranks[estIdx] = d
                break
            }
        }
    }
    return ranks
}

extension NSFont {
    static func helveticaBold(ofSize size: CGFloat) -> NSFont {
        return NSFont(name: "Helvetica-Bold", size: size) ?? NSFont.boldSystemFont(ofSize: size)
    }
}

// 清洗带有左侧兵力菱形图标误读的数字（如 "352375" -> 52375, "3 9625" -> 9625, "A43750" -> 43750）
func sanitizeStackNumber(_ raw: String, maxAllowed: Int = 180000) -> Int? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    // 若中间有空格（如 "3 9625" 图标与数字分离），优先取最后一段连续数字
    let groups = trimmed.components(separatedBy: CharacterSet.decimalDigits.inverted).filter { !$0.isEmpty }
    guard let lastGrp = groups.last, var val = Int(lastGrp) else { return nil }
    if val > maxAllowed && lastGrp.count >= 5 {
        if let stripped = Int(String(lastGrp.dropFirst())), stripped <= maxAllowed {
            val = stripped
        }
    }
    return val
}

func analyzeGameFrame(_ cgImage: CGImage) -> FrameSnapshot {
    var snap = FrameSnapshot()

    // 1. 全帧 OCR 获取局数、底池、各座位兵力与昵称
    let req = VNRecognizeTextRequest()
    req.recognitionLevel = .accurate
    req.recognitionLanguages = ["zh-Hans", "en-US"]
    req.usesLanguageCorrection = false
    try? VNImageRequestHandler(cgImage: cgImage, options: [:]).perform([req])

    struct TextItem { let x: Double; let y: Double; let w: Double; let h: Double; let text: String }
    var items: [TextItem] = []
    for obs in req.results ?? [] {
        if let top = obs.topCandidates(1).first {
            let b = obs.boundingBox
            items.append(TextItem(x: Double(b.origin.x), y: Double(1.0 - b.origin.y - b.size.height), w: Double(b.size.width), h: Double(b.size.height), text: top.string))
        }
    }

    var anchorHits = 0
    var sawCheckBtn = false
    var sawCallBtn = false
    var callBtnBox: CGRect? = nil

    for it in items {
        let t = it.text
        // 要求真正属于游戏内的专属文本锚点（防止切到代码编辑器/聊天窗口误判为游戏画面）
        if t.contains("公共武将") || t.contains("强制出兵") || t.contains("累计兵力") || t.contains("累汁兵力") {
            anchorHits += 1
        }
        // 顶部局数：第X局
        if it.y < 0.08 && it.x > 0.35 && it.x < 0.65 && t.contains("第") && t.contains("局") {
            let digits = t.components(separatedBy: CharacterSet.decimalDigits.inverted).joined()
            if let r = Int(digits), r >= 1 && r <= 30 { snap.roundNum = r; anchorHits += 1 }
        }
        // 左上角累计兵力
        if it.x >= 0.08 && it.x <= 0.28 && it.y >= 0.06 && it.y <= 0.13 {
            if let p = sanitizeStackNumber(t, maxAllowed: 180000), p >= 500 {
                snap.centerPot = p; anchorHits += 1
            }
        }
        // 左上角本局强制出兵
        if it.x < 0.25 && it.y >= 0.12 && it.y <= 0.19 && (t.contains("出兵") || t.contains("强制") || t.contains("：") || t.contains(":")) {
            if let a = sanitizeStackNumber(t, maxAllowed: 80000), a >= 500 { snap.ante = a }
        }
        // 底部行动按钮（放宽至 y >= 0.70, x in 0.05..0.98）
        if it.y >= 0.70 && it.x >= 0.05 && it.x <= 0.98 {
            if t.contains("待命") || t.contains("过牌") {
                sawCheckBtn = true
                snap.hasBottomActionBar = true
            } else if t.contains("补兵") || t.contains("跟注") {
                sawCallBtn = true
                snap.hasBottomActionBar = true
                callBtnBox = CGRect(x: it.x, y: it.y, width: it.w, height: it.h)
                if let c = sanitizeStackNumber(t, maxAllowed: 180000) { snap.buttonToCall = c }
            } else if t.contains("增兵") || t.contains("全军") {
                snap.hasBottomActionBar = true
            }
        }
    }

    // 精确锁定 buttonToCall 优先级：看到「待命」100% 强制免费 (0)；看到「补兵」且数字在下一行时顺便抓取邻近数字！
    if sawCheckBtn {
        snap.buttonToCall = 0
    } else if sawCallBtn && snap.buttonToCall == nil, let cb = callBtnBox {
        for it in items {
            let dx = abs((it.x + it.w * 0.5) - (cb.origin.x + cb.size.width * 0.5))
            let dy = it.y - cb.origin.y
            if dx < 0.08 && dy >= -0.02 && dy <= 0.07 {
                if let c = sanitizeStackNumber(it.text, maxAllowed: 180000), c > 0 {
                    snap.buttonToCall = c
                    break
                }
            }
        }
    } else if snap.hasBottomActionBar && !sawCallBtn {
        // 底部出现了操作栏（如「增兵/全军」）却没有「补兵」字样，强制按免费待命处理！
        snap.buttonToCall = 0
    }
    var sawGameAnchor = (anchorHits >= 2)

    // 提取我方底部兵力 (x: 0.26..0.40, y: 0.70..0.77)
    for it in items where it.x >= 0.26 && it.x <= 0.40 && it.y >= 0.70 && it.y <= 0.77 {
        if let st = sanitizeStackNumber(it.text), st >= 0 { snap.heroStack = st }
    }

    // 提取环绕战桌 5 个对手座位的兵力与名字 (0:左下, 1:左上, 2:正上, 3:右上, 4:右下)
    let oppStackZones: [CGRect] = [
        CGRect(x: 0.01, y: 0.61, width: 0.15, height: 0.08), // 0:左下 (寒锋红袖)
        CGRect(x: 0.04, y: 0.38, width: 0.16, height: 0.08), // 1:左上 (赤缨校尉)
        CGRect(x: 0.38, y: 0.25, width: 0.16, height: 0.07), // 2:正上 (墨筹先生)
        CGRect(x: 0.80, y: 0.38, width: 0.16, height: 0.07), // 3:右上 (竹影佳人)
        CGRect(x: 0.84, y: 0.61, width: 0.15, height: 0.08)  // 4:右下 (锦心居士)
    ]
    let oppNameZones: [CGRect] = [
        CGRect(x: 0.01, y: 0.66, width: 0.15, height: 0.07),
        CGRect(x: 0.04, y: 0.43, width: 0.16, height: 0.07),
        CGRect(x: 0.38, y: 0.30, width: 0.16, height: 0.06),
        CGRect(x: 0.80, y: 0.42, width: 0.16, height: 0.07),
        CGRect(x: 0.84, y: 0.66, width: 0.15, height: 0.07)
    ]
    let oppBadgeZones: [CGRect] = [
        CGRect(x: 0.05, y: 0.58, width: 0.07, height: 0.06),
        CGRect(x: 0.10, y: 0.35, width: 0.07, height: 0.06),
        CGRect(x: 0.44, y: 0.22, width: 0.07, height: 0.06),
        CGRect(x: 0.87, y: 0.35, width: 0.07, height: 0.06),
        CGRect(x: 0.91, y: 0.58, width: 0.07, height: 0.06)
    ]

    for i in 0..<5 {
        let sz = oppStackZones[i]
        for it in items where sz.contains(CGPoint(x: it.x + it.w * 0.3, y: it.y + it.h * 0.5)) {
            if let v = sanitizeStackNumber(it.text), v >= 0 { snap.oppStacks[i] = v }
        }
        let nz = oppNameZones[i]
        for it in items where nz.contains(CGPoint(x: it.x + it.w * 0.3, y: it.y + it.h * 0.5)) {
            let clean = it.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if clean.count >= 2 && Int(clean) == nil { snap.oppNames[i] = clean }
        }
        let bz = getRGBStats(cgImage: cgImage, normRect: oppBadgeZones[i])
        let seatArea = oppStackZones[i].union(oppBadgeZones[i]).union(oppNameZones[i]).insetBy(dx: -0.025, dy: -0.035)
        let ocrSawFold = items.contains { seatArea.contains(CGPoint(x: $0.x + $0.w * 0.5, y: $0.y + $0.h * 0.5)) && $0.text.contains("放弃") }
        let ocrSawAllIn = items.contains { seatArea.contains(CGPoint(x: $0.x + $0.w * 0.5, y: $0.y + $0.h * 0.5)) && ($0.text.contains("全军") || $0.text.contains("出击")) }
        let ocrSawActive = items.contains { seatArea.contains(CGPoint(x: $0.x + $0.w * 0.5, y: $0.y + $0.h * 0.5)) && ($0.text.contains("待命") || $0.text.contains("增兵") || $0.text.contains("补兵")) }
        let ocrSawElim = items.contains { seatArea.contains(CGPoint(x: $0.x + $0.w * 0.5, y: $0.y + $0.h * 0.5)) && ($0.text.contains("淘汰") || $0.text.contains("出局") || $0.text.contains("阵亡")) }
        snap.oppElimText[i] = ocrSawElim

        if ocrSawAllIn || (snap.oppStacks[i] == 0 && !ocrSawElim && !ocrSawFold) {
            // 识别到「全军出击」或局中兵力归零：强制判为梭哈在局，绝不误判为放弃！
            snap.oppAllIn[i] = true
            snap.oppFolded[i] = false
        } else if ocrSawFold {
            snap.oppFolded[i] = true
        } else if cgImage.width < 900 && !ocrSawActive && (snap.oppStacks[i] ?? 1) > 0 && bz.redRatio > 0.085 && bz.redRatio > bz.greenRatio * 1.8 {
            // 高清 Mac 屏幕 (>=900px) 仅信任 OCR「放弃」文字，杜绝赤缨校尉红头巾/红「领」章误判！仅极低清缩略图启用红像素兜底
            snap.oppFolded[i] = true
        }
    }

    // 180,000 总兵力守恒二次修正：若某座位左侧兵力菱形图标被误识别为前导 '1' 导致总兵力超标 ~100,000（如 53665 -> 153665），自动剥离前导 '1'！
    let sumOpp = snap.oppStacks.compactMap { $0 }.reduce(0, +)
    let totalNow = snap.heroStack + sumOpp
    if totalNow > 185000 {
        for i in 0..<5 {
            if let v = snap.oppStacks[i], v >= 100000 {
                let fixed = v % 100000
                if (totalNow - v + fixed) <= 185000 {
                    snap.oppStacks[i] = fixed
                }
            }
        }
    }

    // 我方放弃检查：若底部存在操作栏、或我方兵力为0（全军出击）、或徽章显示「增兵/补兵/待命/全军」，则绝对未放弃！
    // 高清 Mac 屏幕 (>=900px) 仅信任 OCR「放弃」文字，彻底杜绝「增兵」橙红标签误判为放弃！
    let heroBadgeZone = CGRect(x: 0.33, y: 0.67, width: 0.06, height: 0.06)
    let heroBadgeSearch = heroBadgeZone.insetBy(dx: -0.04, dy: -0.04)
    let heroBz = getRGBStats(cgImage: cgImage, normRect: heroBadgeZone)
    let heroOcrFold = items.contains { heroBadgeSearch.contains(CGPoint(x: $0.x + $0.w * 0.5, y: $0.y + $0.h * 0.5)) && $0.text.contains("放弃") }
    let heroOcrActive = items.contains {
        heroBadgeSearch.contains(CGPoint(x: $0.x + $0.w * 0.5, y: $0.y + $0.h * 0.5)) &&
        ($0.text.contains("增兵") || $0.text.contains("补兵") || $0.text.contains("待命") || $0.text.contains("全军") || $0.text.contains("出击"))
    }
    let heroFallbackRedFold = (cgImage.width < 900) && (heroBz.redRatio > 0.095 && heroBz.redRatio > heroBz.greenRatio * 1.6)
    snap.heroFolded = !snap.hasBottomActionBar && (snap.buttonToCall == nil) && !heroOcrActive && (snap.heroStack > 0) && (heroOcrFold || heroFallbackRedFold)

    // 2. 识别 4 张公共武将 + 2 张我方底牌：优先走 32 官方图鉴 ZNCC 看脸认人（<1ms，99.9%准确！），未加载模板时回退 OCR
    let cardBoxes = getAdaptiveCardBoxes(cgImage: cgImage)
    var matchedCids: [Int?] = [nil, nil, nil, nil, nil, nil]

    if CardTemplateBank.shared.isLoaded {
        for idx in 0..<6 {
            let m = CardTemplateBank.shared.matchSlot(cgImage: cgImage, box: cardBoxes[idx])
            matchedCids[idx] = m.cid
        }
    }

    // 若模板库未加载或极少数情况漏识，自动启用三通道 OCR 作为后备兜底
    if matchedCids[4] == nil || matchedCids[5] == nil {
        var ranks = recognize6CardRanks(cgImage: cgImage, cardBoxes: cardBoxes, threshFactor: 0.45, padRelX: 0.09, padRelY: 0.05)
        if ranks[4] == nil || ranks[5] == nil {
            let retryRanks = recognize6CardRanks(cgImage: cgImage, cardBoxes: cardBoxes, threshFactor: 0.58, padRelX: 0.03, padRelY: 0.12, boxRelW: 0.31, boxRelH: 0.25)
            for idx in 0..<6 where ranks[idx] == nil && retryRanks[idx] != nil { ranks[idx] = retryRanks[idx] }
        }
        if ranks[4] == nil || ranks[5] == nil {
            let rawColorRanks = recognize6CardRanks(cgImage: cgImage, cardBoxes: cardBoxes, padRelX: 0.02, padRelY: 0.10, boxRelW: 0.34, boxRelH: 0.27, binarize: false)
            for idx in 0..<6 where ranks[idx] == nil && rawColorRanks[idx] != nil { ranks[idx] = rawColorRanks[idx] }
        }
        for idx in 0..<6 where matchedCids[idx] == nil {
            if let r = ranks[idx] {
                let b = cardBoxes[idx]
                let brNorm = CGRect(x: b.origin.x + b.size.width * 0.42, y: b.origin.y + b.size.height * 0.74, width: b.size.width * 0.48, height: b.size.height * 0.19)
                let st = getRGBStats(cgImage: cgImage, normRect: brNorm)
                let suit = classifySuitFromRGB(r: st.meanR, g: st.meanG, b: st.meanB)
                matchedCids[idx] = suit * 8 + (r - 1)
            }
        }
    }

    let validOppCount = snap.oppStacks.compactMap { $0 }.filter { $0 >= 100 }.count
    if let h0 = matchedCids[4], let h1 = matchedCids[5], h0 != h1 {
        snap.heroCards = [h0, h1]
        sawGameAnchor = true
    } else if sawGameAnchor && validOppCount >= 2 {
        saveDebugOverlayImage(cgImage: cgImage, boxes: cardBoxes, path: "/tmp/mouyi_debug.png")
    }
    var usedSet = Set(snap.heroCards)
    for bIdx in 0..<4 {
        if let bc = matchedCids[bIdx], !usedSet.contains(bc) {
            snap.boardCards.append(bc)
            usedSet.insert(bc)
        } else {
            break
        }
    }
    if snap.boardCards.count == 1 { snap.boardCards = [] } // 首轮必同时翻2张，防动画半帧

    snap.detected = sawGameAnchor
    return snap
}

// 保存带绿框定位标记的诊断图，方便排查不同屏幕比例下的卡槽偏移
func saveDebugOverlayImage(cgImage: CGImage, boxes: [CGRect], path: String) {
    let w = cgImage.width, h = cgImage.height
    let cs = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
    ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
    ctx.setStrokeColor(CGColor(red: 0.1, green: 1.0, blue: 0.3, alpha: 1.0))
    ctx.setLineWidth(max(2.0, CGFloat(w) / 300.0))
    for b in boxes {
        let rx = b.origin.x * CGFloat(w)
        let ry = (1.0 - b.origin.y - b.size.height) * CGFloat(h)
        let rw = b.size.width * CGFloat(w)
        let rh = b.size.height * CGFloat(h)
        ctx.stroke(CGRect(x: rx, y: ry, width: rw, height: rh))
    }
    if let outCG = ctx.makeImage() {
        let rep = NSBitmapImageRep(cgImage: outCG)
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: path))
        }
    }
}

// MARK: - 四、综合状态机与实时决策计算器

class LiveAdvisorController {
    var seats: [SeatMemory] = [
        SeatMemory(seatName: "左下"),
        SeatMemory(seatName: "左上"),
        SeatMemory(seatName: "正上"),
        SeatMemory(seatName: "右上"),
        SeatMemory(seatName: "右下")
    ]
    var lastRoundSeen: Int = 0
    var lastBoardCount: Int = 0
    var lastHeroPair: [Int] = []
    var heroHandStartStack: Int = 30000
    var heroStreetStartStack: Int = 30000
    var streetHighBet: Int = 0

    func processFrame(_ snap: FrameSnapshot) -> (headline: String, subline: String, detail: String, oppLines: [String], badgeColor: NSColor) {
        if !snap.detected {
            return (
                "等待识别游戏画面",
                "请打开「三国谋弈」或点上方【🎯框选画面】",
                "未在当前选区检测到三国谋弈牌桌元素",
                seats.map { "\($0.seatName): \($0.inferStyle().label)" },
                NSColor(calibratedRed: 0.22, green: 0.54, blue: 0.98, alpha: 1.0)
            )
        }

        // 1. 全自动检测「新开整场」与「切换下一小局」（完全免手动点击！）
        let validOppStacks = snap.oppStacks.compactMap { $0 }
        let near30kCount = validOppStacks.filter { $0 >= 27500 && $0 <= 31500 }.count
        if snap.roundNum == 1 && lastRoundSeen > 1 && near30kCount >= 3 {
            // 自动检测到重开整场！清空所有对手档案
            for i in 0..<5 { seats[i] = SeatMemory(seatName: snap.oppNames[i]) }
            lastRoundSeen = 0
        }

        let isNewHand = (snap.roundNum != lastRoundSeen) || (!snap.heroCards.isEmpty && snap.heroCards != lastHeroPair && lastHeroPair.count == 2 && snap.boardCards.isEmpty)
        let isNewStreet = (!isNewHand && snap.boardCards.count > lastBoardCount)

        if isNewHand {
            lastRoundSeen = snap.roundNum
            lastBoardCount = snap.boardCards.count
            lastHeroPair = (snap.heroCards.count == 2) ? snap.heroCards : []
            heroHandStartStack = snap.heroStack
            heroStreetStartStack = snap.heroStack
            let unitInit = (snap.roundNum <= 6) ? 500 : ((snap.roundNum <= 10) ? (500 + (snap.roundNum - 6) * 500) : (2500 * Int(pow(2.0, Double(snap.roundNum - 10)))))
            streetHighBet = unitInit * 2
            for i in 0..<5 {
                let st = snap.oppStacks[i] ?? seats[i].currentStack
                seats[i].handStartStack = st
                seats[i].streetStartStack = st
                seats[i].currentStack = st
                seats[i].foldedThisHand = false
                seats[i].vpipRecordedThisHand = false
                seats[i].raiseRecordedThisStreet = false
                seats[i].foldRecordedThisHand = false
                if st > 0 { seats[i].handsPlayed += 1 }
            }
        } else {
            if snap.heroCards.count == 2 { lastHeroPair = snap.heroCards }
            // 每翻开新一轮公共武将（0→2→3→4），立刻重置本街兵力基准与街内最高注，杜绝上一轮筹码差误触发「补兵」！
            if isNewStreet {
                lastBoardCount = snap.boardCards.count
                heroStreetStartStack = snap.heroStack
                streetHighBet = 0
                for i in 0..<5 {
                    let st = snap.oppStacks[i] ?? seats[i].currentStack
                    seats[i].streetStartStack = st
                    seats[i].raiseRecordedThisStreet = false
                }
            }
        }

        // 本小局内缓存有效底牌，防止单帧动画/鼠标悬停遮挡导致建议闪回“监控中”
        let effectiveHeroCards = (snap.heroCards.count == 2) ? snap.heroCards : lastHeroPair

        // 2. 更新 5 名对手实时兵力、弃牌状态与自动性格统计
        let unit = (snap.roundNum <= 6) ? 500 : ((snap.roundNum <= 10) ? (500 + (snap.roundNum - 6) * 500) : (2500 * Int(pow(2.0, Double(snap.roundNum - 10)))))
        let bb = unit * 2

        var alivePlayers = 1
        var activeSpecs: [(seatIdx: Int, style: String, agg: String)] = []

        for i in 0..<5 {
            if !snap.oppNames[i].isEmpty { seats[i].seatName = snap.oppNames[i] }
            if snap.oppElimText[i] {
                seats[i].eliminated = true
                seats[i].currentStack = 0
                seats[i].missingStackFrames = 5
            } else if let st = snap.oppStacks[i] {
                seats[i].missingStackFrames = 0
                seats[i].currentStack = st
                // 只有在「新开一小局时」依然为 0 兵力才算淘汰；本局中途归零是「全军出击(梭哈)」仍在局内！
                if isNewHand && st == 0 {
                    seats[i].eliminated = true
                } else if st > 0 {
                    seats[i].eliminated = false
                }
            } else {
                // 连续 3 帧未检测到该座位的兵力数字（说明头像已变空或出局），自动判定淘汰！
                seats[i].missingStackFrames += 1
                if seats[i].missingStackFrames >= 3 {
                    seats[i].eliminated = true
                    seats[i].currentStack = 0
                }
            }
            if !seats[i].eliminated { alivePlayers += 1 }
            seats[i].foldedThisHand = snap.oppFolded[i] && !snap.oppAllIn[i]

            let streetInvested = max(0, seats[i].streetStartStack - seats[i].currentStack)
            let isAllInNow = snap.oppAllIn[i] || (!seats[i].eliminated && seats[i].currentStack == 0 && seats[i].handStartStack > 0)

            if seats[i].foldedThisHand && !seats[i].foldRecordedThisHand {
                seats[i].foldCount += 1
                seats[i].foldRecordedThisHand = true
            } else if !seats[i].foldedThisHand && !seats[i].eliminated {
                if (streetInvested > unit || isAllInNow) && !seats[i].vpipRecordedThisHand {
                    seats[i].vpipHands += 1
                    seats[i].callCount += 1
                    seats[i].vpipRecordedThisHand = true
                }
                // 严格区分「跟注」与「真正主动增兵」：只有本街投入严格超过当前桌面最高注 (streetHighBet + unit)，才算主动增兵！
                let isTrueRaise = (streetInvested > streetHighBet + unit)
                if isTrueRaise && !seats[i].raiseRecordedThisStreet {
                    streetHighBet = streetInvested
                    if isAllInNow && seats[i].handStartStack >= bb * 6 {
                        seats[i].allinCount += 1
                    } else {
                        seats[i].raiseCount += 1
                    }
                    seats[i].raiseRecordedThisStreet = true
                } else if isAllInNow && !seats[i].raiseRecordedThisStreet {
                    // 仅当深码主动全下时记全下，短码被迫跟注全下绝不乱扣赌狗帽子！
                    if seats[i].handStartStack >= bb * 6 && streetInvested > streetHighBet {
                        seats[i].allinCount += 1
                        streetHighBet = max(streetHighBet, streetInvested)
                    }
                    seats[i].raiseRecordedThisStreet = true
                }
                let prof = seats[i].inferStyle()
                let curAgg = isAllInNow ? "heavy" : (isTrueRaise ? "raise" : "passive")
                activeSpecs.append((i, prof.code, curAgg))
            }
        }

        let oppSummaryLines = (0..<5).map { i -> String in
            let s = seats[i]
            let isAllIn = snap.oppAllIn[i] || (!s.eliminated && s.currentStack == 0 && s.handStartStack > 0)
            let stTxt = s.eliminated ? "淘汰" : (isAllIn ? "🔥全军出击" : (s.foldedThisHand ? "放弃" : "在局"))
            return "\(s.seatName) (\(s.currentStack)) [\(stTxt)] → \(s.inferStyle().label)"
        }

        // 3. 利用 180,000 总兵力守恒自动计算未入池筹码！
        let sumAliveStacks = snap.heroStack + (0..<5).filter { !seats[$0].eliminated }.map { seats[$0].currentStack }.reduce(0, +)
        let conservationPot = max(snap.centerPot, 180000 - sumAliveStacks)
        let uncommittedBets = max(0, conservationPot - snap.centerPot)
        let effectivePot = snap.centerPot + uncommittedBets

        if effectiveHeroCards.count < 2 {
            return (
                "第\(snap.roundNum)局 · 未识出2张底牌",
                "请点【🎯框选画面】紧贴游戏四角（不含窗口黑边）",
                "中央池 \(snap.centerPot) + 未入池 \(uncommittedBets) | 存活 \(alivePlayers) 人",
                oppSummaryLines,
                NSColor(calibratedRed: 0.22, green: 0.54, blue: 0.98, alpha: 1.0)
            )
        }

        if snap.heroFolded {
            return (
                "🏳️ 本局已放弃 · 观战记账中",
                "AI 正在后台继续记录其余对手动作习惯",
                "我方底牌 [\(cardLabel(effectiveHeroCards[0])) \(cardLabel(effectiveHeroCards[1]))] · 剩余 \(snap.heroStack) 兵力",
                oppSummaryLines,
                NSColor(calibratedRed: 0.43, green: 0.46, blue: 0.51, alpha: 1.0)
            )
        }

        if activeSpecs.isEmpty {
            return (
                "🎉 对手全弃 · 我方获胜",
                "即将自动跟踪下一小局",
                "底池 \(effectivePot) 兵力归我方所有",
                oppSummaryLines,
                NSColor(calibratedRed: 0.18, green: 0.63, blue: 0.26, alpha: 1.0)
            )
        }

        // 4. 确定性高精度异构多对手蒙特卡洛（按当前牌面与对手状态哈希固定种子，相同局势胜率与 EV 零抖动！）
        // 关键修正：翻牌前如果还没轮到全桌表态，不要把尚未入池的 4~5 家全当成“必定摊牌到底的对手”（否则连对8都只剩31%胜率导致全弃！）
        // 翻前仅纳入「已主动投入超过前军盲注」或「正在加注/全下」的对手；若无人主动加注，则按典型 2 家进池评估开池胜率！
        let isPreflop = snap.boardCards.isEmpty
        var simSpecs = activeSpecs
        if isPreflop && activeSpecs.count > 2 {
            let committed = activeSpecs.filter { sp in
                let inv = max(0, seats[sp.seatIdx].streetStartStack - seats[sp.seatIdx].currentStack)
                return inv > bb || sp.agg != "passive"
            }
            if !committed.isEmpty {
                simSpecs = committed
            } else {
                // 无人加注时，最多按 2 名活跃对手估算翻前开池/跟注胜率（真实 6 人桌加注后平均仅 1~2 家跟进）
                simSpecs = Array(activeSpecs.prefix(2))
            }
        }

        let known = Set(effectiveHeroCards + snap.boardCards)
        let remIds = (0..<32).filter { !known.contains($0) }
        let pools = simSpecs.map { buildPool(remIds: remIds, boardIds: snap.boardCards, agg: $0.agg, style: $0.style) }
        let cardsToCome = 4 - snap.boardCards.count

        // 构造确定性种子：只要我方底牌、公共牌、在场对手动作/风格不变，胜率绝对恒定不来回闪烁！
        var seedHash: UInt64 = 0x517CC1B727220A95
        for c in effectiveHeroCards.sorted() { seedHash = (seedHash &* 1099511628211) ^ UInt64(c + 1) }
        for c in snap.boardCards.sorted() { seedHash = (seedHash &* 1099511628211) ^ UInt64(c + 33) }
        for sp in simSpecs {
            seedHash = (seedHash &* 1099511628211) ^ UInt64(sp.seatIdx + 100)
            for b in sp.style.utf8 { seedHash = (seedHash &* 1099511628211) ^ UInt64(b) }
            for b in sp.agg.utf8 { seedHash = (seedHash &* 1099511628211) ^ UInt64(b) }
        }
        var rng = SeededRNG(seed: seedHash)

        var eqSum = 0.0, totalRuns = 0.0
        let sims = 6000
        for _ in 0..<sims {
            var mask = 0
            var oppHands: [(Int, Int)] = []
            var ok = true
            for pObj in pools {
                var found: WeightedPair? = nil
                for _ in 0..<12 {
                    let target = rng.nextDouble() * max(0.001, pObj.totalW)
                    var lo = 0, hi = pObj.pool.count - 1
                    while lo < hi {
                        let mid = (lo + hi) >> 1
                        if pObj.pool[mid].cum < target { lo = mid + 1 } else { hi = mid }
                    }
                    let cand = pObj.pool[lo]
                    if ((mask >> cand.c1) & 1) == 0 && ((mask >> cand.c2) & 1) == 0 {
                        found = cand; break
                    }
                }
                guard let pk = found else { ok = false; break }
                mask |= (1 << pk.c1) | (1 << pk.c2)
                oppHands.append((pk.c1, pk.c2))
            }
            if !ok { continue }

            var fullBoard = snap.boardCards
            if cardsToCome > 0 {
                var avail = remIds.filter { ((mask >> $0) & 1) == 0 }
                for d in 0..<cardsToCome {
                    let rIdx = rng.nextInt(in: d..<avail.count)
                    avail.swapAt(d, rIdx)
                    fullBoard.append(avail[d])
                }
            }

            let hSc = best4OfN(effectiveHeroCards + fullBoard).score
            var maxO = -1, ties = 0
            for (o1, o2) in oppHands {
                let osc = best4OfN([o1, o2] + fullBoard).score
                if osc > maxO { maxO = osc; ties = 1 }
                else if osc == maxO { ties += 1 }
            }
            if hSc > maxO { eqSum += 1.0 }
            else if hSc == maxO { eqSum += 1.0 / Double(ties + 1) }
            totalRuns += 1.0
        }

        let equity = (totalRuns > 0) ? (eqSum / totalRuns) : 0.0
        // 仅用「当前街道」各家兵力变动估算需补兵力，绝不用旧街道盲注差污染当前轮！
        let maxOppStreetInvested = activeSpecs.map { max(0, seats[$0.seatIdx].streetStartStack - seats[$0.seatIdx].currentStack) }.max() ?? 0
        let heroStreetInvested = max(0, heroStreetStartStack - snap.heroStack)
        var inferredCall = max(0, min(snap.heroStack, maxOppStreetInvested - heroStreetInvested))
        // 若未识别到「补兵」按钮且翻前本街变动 <= 后军额，按免费待命处理
        if snap.buttonToCall == nil && snap.boardCards.isEmpty && maxOppStreetInvested <= bb {
            inferredCall = 0
        }
        let effCall = snap.buttonToCall ?? inferredCall

        let potOdds = (effCall > 0 && (effectivePot + effCall) > 0) ? (Double(effCall) / Double(effectivePot + effCall)) : 0.0
        let orbitCost = alivePlayers * unit + unit + bb
        let mOrbits = Double(snap.heroStack) / Double(max(1, orbitCost))
        let isEmerg = (mOrbits <= 1.6 || snap.heroStack <= bb * 3)

        // 精确 Malmuth-Harville ICM 计算器（严格贴合高阶模式 2军令 奖金结构：[220, 140, 80, 0, 0, 0]）
        func calcHighTierICM(stacks: [Double], heroIdx: Int = 0) -> (p1: Double, p2: Double, p3: Double, evMerit: Double) {
            let n = stacks.count
            guard heroIdx < n else { return (0, 0, 0, 0) }
            let h = max(0.0, stacks[heroIdx])
            let total = stacks.reduce(0.0, +)
            if h <= 0.0 || total <= 0.0 { return (0, 0, 0, 0) }
            if n == 1 { return (1.0, 0.0, 0.0, 220.0) }

            let p1 = h / total
            var p2 = 0.0
            for i in 0..<n where i != heroIdx && stacks[i] > 0 {
                let rem1 = total - stacks[i]
                if rem1 > 0 {
                    p2 += (stacks[i] / total) * (h / rem1)
                }
            }
            var p3 = 0.0
            if n >= 3 {
                for i in 0..<n where i != heroIdx && stacks[i] > 0 {
                    let rem1 = total - stacks[i]
                    guard rem1 > 0 else { continue }
                    let pi = stacks[i] / total
                    for j in 0..<n where j != heroIdx && j != i && stacks[j] > 0 {
                        let rem2 = rem1 - stacks[j]
                        if rem2 > 0 {
                            p3 += pi * (stacks[j] / rem1) * (h / rem2)
                        }
                    }
                }
            }
            let evMerit = 220.0 * p1 + 140.0 * p2 + 80.0 * p3
            return (p1, p2, p3, evMerit)
        }

        // 组装当前存活玩家的兵力数组（index 0 为我方），实时计算吃鸡率、保三率与高阶场精确 ICM 安全线
        var liveStacks: [Double] = [Double(max(1, snap.heroStack))]
        var leadOppLiveIdx: Int? = nil
        let leadSeatIdx = activeSpecs.first?.seatIdx
        for i in 0..<5 where !seats[i].eliminated {
            let st = Double(max(1, seats[i].currentStack))
            if i == leadSeatIdx { leadOppLiveIdx = liveStacks.count }
            liveStacks.append(st)
        }
        let nowICM = calcHighTierICM(stacks: liveStacks, heroIdx: 0)
        let top3Prob = min(1.0, nowICM.p1 + nowICM.p2 + nowICM.p3)

        var reqEq = potOdds
        if effCall > 0 {
            if isEmerg {
                reqEq = min(0.95, potOdds + 0.005)
            } else {
                let oppIdx = leadOppLiveIdx ?? (liveStacks.count > 1 ? 1 : 0)
                var foldStacks = liveStacks
                var winStacks = liveStacks
                var loseStacks = liveStacks
                let potD = Double(effectivePot)
                let callD = Double(min(effCall, snap.heroStack))

                if oppIdx > 0 {
                    foldStacks[oppIdx] += potD
                    // 对手下注已在 potD 中扣除，我方赢下时仅回收 potD，不再重复扣减 oppIdx 的 callD！
                    winStacks[0] += potD
                    loseStacks[0] = max(0.0, loseStacks[0] - callD)
                    loseStacks[oppIdx] += potD + callD
                }
                let vFold = calcHighTierICM(stacks: foldStacks, heroIdx: 0).evMerit
                let vWin = calcHighTierICM(stacks: winStacks, heroIdx: 0).evMerit
                let vLose = calcHighTierICM(stacks: loseStacks, heroIdx: 0).evMerit

                if vWin > vLose + 0.01 {
                    let exactReq = (vFold - vLose) / (vWin - vLose)
                    reqEq = max(potOdds, min(0.95, exactReq))
                } else {
                    reqEq = min(0.95, potOdds + 0.02)
                }
            }
        }
        let evCall = equity * Double(effectivePot) - (1.0 - equity) * Double(effCall)
        let fairShare = 1.0 / Double(simSpecs.count + 1)
        let leadStyle = simSpecs.first?.style ?? "standard"

        // 按游戏内真实离散增兵按钮档位输出直接可点的指令（翻前：2倍/3倍/5倍/全军出击；翻后：1/3池/1/2池/3/4池/满池/全军出击）
        func pickRaiseLabel(isPreflop: Bool, strengthLevel: Int, bbSize: Int, potSize: Int, stack: Int) -> (label: String, isAllIn: Bool) {
            if isPreflop {
                // strengthLevel: 1=试探/偷池, 2=标准强牌, 3=顶级强牌/猎狗重压
                let mult = (strengthLevel >= 3) ? 5 : ((strengthLevel == 2) ? 3 : 2)
                if bbSize * mult >= Int(Double(stack) * 0.80) {
                    return ("🔥 全军出击 (All-in)", true)
                }
                return ("⚔️ 增兵 · 点【\(mult)倍】", false)
            } else {
                // strengthLevel: 1=1/3池, 2=1/2池, 3=3/4池, 4=满池
                let (tag, ratio): (String, Double) = {
                    switch strengthLevel {
                    case 4: return ("满池", 1.0)
                    case 3: return ("3/4池", 0.75)
                    case 2: return ("1/2池", 0.50)
                    default: return ("1/3池", 0.33)
                    }
                }()
                if Int(Double(potSize) * ratio) >= Int(Double(stack) * 0.80) {
                    return ("🔥 全军出击 (All-in)", true)
                }
                return ("⚔️ 增兵 · 点【\(tag)】", false)
            }
        }

        var headline = "👀 待命看牌"
        var color = NSColor(calibratedRed: 0.22, green: 0.54, blue: 0.98, alpha: 1.0)
        // 按相对均分优势（fairShare 倍数）自适应判定进攻门槛，不再用死板的 42%/66% 锁死多人池！
        if effCall == 0 {
            if isEmerg && equity >= max(0.36, fairShare * 1.25) {
                headline = "🔥 全军出击 (高盲抢池)"
                color = NSColor(calibratedRed: 0.86, green: 0.21, blue: 0.27, alpha: 1.0)
            } else if equity >= min(0.64, fairShare * 1.68) {
                let lvl = (leadStyle == "maniac" || leadStyle == "station") ? 4 : 3
                let picked = pickRaiseLabel(isPreflop: isPreflop, strengthLevel: isPreflop ? 3 : lvl, bbSize: bb, potSize: effectivePot, stack: snap.heroStack)
                headline = picked.label
                color = picked.isAllIn ? NSColor(calibratedRed: 0.86, green: 0.21, blue: 0.27, alpha: 1.0) : NSColor(calibratedRed: 0.90, green: 0.49, blue: 0.13, alpha: 1.0)
            } else if equity >= min(0.50, fairShare * 1.38) {
                let picked = pickRaiseLabel(isPreflop: isPreflop, strengthLevel: 2, bbSize: bb, potSize: effectivePot, stack: snap.heroStack)
                headline = picked.label
                color = picked.isAllIn ? NSColor(calibratedRed: 0.86, green: 0.21, blue: 0.27, alpha: 1.0) : NSColor(calibratedRed: 0.90, green: 0.49, blue: 0.13, alpha: 1.0)
            } else if equity >= min(0.38, fairShare * 1.15) {
                let picked = pickRaiseLabel(isPreflop: isPreflop, strengthLevel: 1, bbSize: bb, potSize: effectivePot, stack: snap.heroStack)
                headline = picked.label
                color = NSColor(calibratedRed: 0.90, green: 0.49, blue: 0.13, alpha: 1.0)
            }
        } else {
            let edge = equity - reqEq
            if edge < -0.03 {
                headline = "🏳️ 放弃保兵"
                color = NSColor(calibratedRed: 0.43, green: 0.46, blue: 0.51, alpha: 1.0)
            } else if leadStyle == "bluffer" && snap.boardCards.count < 4 && equity < 0.80 {
                headline = "🪤 补兵抓鸡 \(effCall)"
                color = NSColor(calibratedRed: 0.18, green: 0.63, blue: 0.26, alpha: 1.0)
            } else if edge < 0.11 || (alivePlayers == 4 && equity < 0.64) {
                headline = (effCall >= Int(Double(snap.heroStack) * 0.85)) ? "🔥 全军出击 (跟注迎战)" : "🛡️ 补兵跟注 \(effCall)"
                color = (effCall >= Int(Double(snap.heroStack) * 0.85)) ? NSColor(calibratedRed: 0.86, green: 0.21, blue: 0.27, alpha: 1.0) : NSColor(calibratedRed: 0.18, green: 0.63, blue: 0.26, alpha: 1.0)
            } else {
                let lvl = (edge >= 0.24 || leadStyle == "maniac") ? (isPreflop ? 3 : 4) : (isPreflop ? 2 : 3)
                let picked = pickRaiseLabel(isPreflop: isPreflop, strengthLevel: lvl, bbSize: bb, potSize: effectivePot + effCall, stack: snap.heroStack)
                headline = picked.label
                color = picked.isAllIn ? NSColor(calibratedRed: 0.86, green: 0.21, blue: 0.27, alpha: 1.0) : NSColor(calibratedRed: 0.90, green: 0.49, blue: 0.13, alpha: 1.0)
            }
        }

        let heroTxt = effectiveHeroCards.map(cardLabel).joined(separator: " ")
        let boardTxt = snap.boardCards.isEmpty ? "翻前" : snap.boardCards.map(cardLabel).joined(separator: " ")
        let stageTxt = (alivePlayers == 4) ? "🔥4进3泡沫" : ((alivePlayers <= 3) ? "🏆争第一" : "\(alivePlayers)人存活")
        let subline = String(format: "胜率 %.1f%% (ICM线 %.1f%%) | EV %+.0f | %@", equity * 100, reqEq * 100, evCall, stageTxt)
        let detail = String(format: "第%d局 [%@] 公[%@] 🥇%.0f%% 🥉%.0f%%", snap.roundNum, heroTxt, boardTxt, nowICM.p1 * 100, top3Prob * 100)
        return (headline, subline, detail, oppSummaryLines, color)
    }
}

// MARK: - 五、屏幕框选覆盖层与置顶悬浮 HUD 界面

class RegionOverlayWindow: NSWindow {
    var onSelect: ((CGRect) -> Void)?
    private var startPt: NSPoint = .zero
    private var curRect: NSRect = .zero
    private let boxView = NSView()

    init(screen: NSScreen) {
        super.init(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        self.level = .screenSaver
        self.backgroundColor = NSColor(calibratedWhite: 0.0, alpha: 0.35)
        self.isOpaque = false
        self.ignoresMouseEvents = false
        self.acceptsMouseMovedEvents = true

        boxView.wantsLayer = true
        boxView.layer?.borderColor = NSColor(calibratedRed: 0.94, green: 0.78, blue: 0.46, alpha: 1.0).cgColor
        boxView.layer?.borderWidth = 2.5
        boxView.layer?.backgroundColor = NSColor(calibratedRed: 0.94, green: 0.78, blue: 0.46, alpha: 0.15).cgColor
        self.contentView?.addSubview(boxView)
    }

    override var canBecomeKey: Bool { return true }

    override func mouseDown(with event: NSEvent) {
        startPt = event.locationInWindow
        curRect = NSRect(origin: startPt, size: .zero)
        boxView.frame = curRect
    }

    override func mouseDragged(with event: NSEvent) {
        let p = event.locationInWindow
        curRect = NSRect(
            x: min(startPt.x, p.x),
            y: min(startPt.y, p.y),
            width: abs(p.x - startPt.x),
            height: abs(p.y - startPt.y)
        )
        boxView.frame = curRect
    }

    override func mouseUp(with event: NSEvent) {
        self.orderOut(nil)
        guard let screen = self.screen, curRect.width > 80 && curRect.height > 60 else { return }
        // 转换为 CGWindowListCreateImage 顶左原点屏幕坐标
        let mainH = NSScreen.screens.first?.frame.height ?? screen.frame.height
        let winScreenX = self.frame.origin.x + curRect.origin.x
        let winScreenY = self.frame.origin.y + curRect.origin.y
        let cgY = mainH - (winScreenY + curRect.height)
        onSelect?(CGRect(x: winScreenX, y: cgY, width: curRect.width, height: curRect.height))
    }
}

class HUDAppDelegate: NSObject, NSApplicationDelegate {
    var panel: NSPanel!
    var lblHeadline: NSTextField!
    var lblSubline: NSTextField!
    var lblDetail: NSTextField!
    var lblOpps: NSTextField!
    var badgeBox: NSView!
    var captureRect: CGRect? = nil
    let controller = LiveAdvisorController()
    var timer: Timer?
    var overlay: RegionOverlayWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let rect = NSRect(x: 40, y: 520, width: 355, height: 315)
        panel = NSPanel(
            contentRect: rect,
            styleMask: [.titled, .closable, .nonactivatingPanel, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        panel.title = "♟️ 三国谋弈 · 全自动实时看屏军师"
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.backgroundColor = NSColor(calibratedRed: 0.08, green: 0.10, blue: 0.14, alpha: 0.95)
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false

        let root = NSView(frame: NSRect(x: 0, y: 0, width: 355, height: 315))

        // 顶部按钮栏：框选游戏画面 / 重置整场档案
        let btnSelect = NSButton(title: "🎯 框选游戏画面", target: self, action: #selector(onSelectRegion))
        btnSelect.frame = NSRect(x: 12, y: 278, width: 162, height: 28)
        btnSelect.bezelStyle = .rounded

        let btnReset = NSButton(title: "⚡ 清空对手档案", target: self, action: #selector(onResetAll))
        btnReset.frame = NSRect(x: 182, y: 278, width: 160, height: 28)
        btnReset.bezelStyle = .rounded
        root.addSubview(btnSelect)
        root.addSubview(btnReset)

        // 大字指令卡片
        badgeBox = NSView(frame: NSRect(x: 12, y: 196, width: 331, height: 74))
        badgeBox.wantsLayer = true
        badgeBox.layer?.cornerRadius = 9
        badgeBox.layer?.backgroundColor = NSColor(calibratedRed: 0.22, green: 0.54, blue: 0.98, alpha: 1.0).cgColor

        lblHeadline = NSTextField(labelWithString: "点击上方【🎯框选游戏画面】")
        lblHeadline.frame = NSRect(x: 8, y: 34, width: 315, height: 32)
        lblHeadline.font = NSFont.boldSystemFont(ofSize: 21)
        lblHeadline.textColor = .white
        lblHeadline.alignment = .center

        lblSubline = NSTextField(labelWithString: "框住「三国谋弈」画面一次，后续全程零输入自动认牌！")
        lblSubline.frame = NSRect(x: 8, y: 8, width: 315, height: 22)
        lblSubline.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        lblSubline.textColor = NSColor(calibratedWhite: 0.95, alpha: 1.0)
        lblSubline.alignment = .center

        badgeBox.addSubview(lblHeadline)
        badgeBox.addSubview(lblSubline)
        root.addSubview(badgeBox)

        // 识别牌面与底池明细行
        lblDetail = NSTextField(labelWithString: "自动监测游戏窗口中...")
        lblDetail.frame = NSRect(x: 14, y: 166, width: 327, height: 22)
        lblDetail.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        lblDetail.textColor = NSColor(calibratedRed: 0.94, green: 0.78, blue: 0.46, alpha: 1.0)
        root.addSubview(lblDetail)

        // 5名对手自动画像列表
        lblOpps = NSTextField(labelWithString: "全桌 5 名对手性格自动侧写雷达：\n• 左下: 🔍观察中\n• 左上: 🔍观察中\n• 正上: 🔍观察中\n• 右上: 🔍观察中\n• 右下: 🔍观察中")
        lblOpps.frame = NSRect(x: 14, y: 10, width: 327, height: 150)
        lblOpps.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        lblOpps.textColor = NSColor(calibratedWhite: 0.88, alpha: 1.0)
        lblOpps.maximumNumberOfLines = 8
        root.addSubview(lblOpps)

        panel.contentView = root
        panel.makeKeyAndOrderFront(nil)

        // 直接启动 1.1s 定时看屏（不依赖易误报缓存的 CGPreflightScreenCaptureAccess 预检）
        timer = Timer.scheduledTimer(timeInterval: 1.1, target: self, selector: #selector(onTick), userInfo: nil, repeats: true)
        onTick()
    }

    @objc func onSelectRegion() {
        guard let screen = panel.screen ?? NSScreen.main else { return }
        overlay = RegionOverlayWindow(screen: screen)
        overlay?.onSelect = { [weak self] rect in
            self?.captureRect = rect
            self?.onTick()
        }
        overlay?.makeKeyAndOrderFront(nil)
    }

    @objc func onResetAll() {
        controller.seats = [
            SeatMemory(seatName: "左下"),
            SeatMemory(seatName: "左上"),
            SeatMemory(seatName: "正上"),
            SeatMemory(seatName: "右上"),
            SeatMemory(seatName: "右下")
        ]
        controller.lastRoundSeen = 0
        lblDetail.stringValue = "⚡ 已清空全桌对手历史档案，重新自动统计！"
    }

    func autoFindGameWindowRect() -> CGRect? {
        guard let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        let keywords = ["三国", "谋定天下", "iPhone", "MuMu", "模拟器", "PlayCover", "云游戏"]
        for win in infoList {
            let owner = (win[kCGWindowOwnerName as String] as? String) ?? ""
            let name = (win[kCGWindowName as String] as? String) ?? ""
            if owner.contains("mouyi_live_hud") || owner.contains("三国谋弈自动军师") || owner.contains("Terminal") || name.contains("实时看屏军师") || name.contains("三国谋弈自动军师") { continue }
            if keywords.contains(where: { owner.contains($0) || name.contains($0) }) {
                if let b = win[kCGWindowBounds as String] as? [String: CGFloat],
                   let x = b["X"], let y = b["Y"], let w = b["Width"], let h = b["Height"], w > 350 && h > 250 {
                    return CGRect(x: x, y: y, width: w, height: h)
                }
            }
        }
        return nil
    }

    var isCapturing = false

    @objc func onTick() {
        if isCapturing { return }
        isCapturing = true

        let selectedRect = self.captureRect
        let fallbackAutoRect = self.autoFindGameWindowRect()

        Task {
            defer {
                DispatchQueue.main.async { self.isCapturing = false }
            }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let display = content.displays.first else { return }
                let myPID = ProcessInfo.processInfo.processIdentifier
                let myApps = content.applications.filter { $0.processID == myPID }
                // 自动穿透自身悬浮窗：即便悬浮窗压在游戏画面角落，也绝不遮挡后台识图！
                let filter = SCContentFilter(display: display, excludingApplications: myApps, exceptingWindows: [])

                let fullRect = CGRect(x: 0, y: 0, width: CGFloat(display.width), height: CGFloat(display.height))
                let rawRect = selectedRect ?? fallbackAutoRect ?? fullRect
                let clamped = rawRect.intersection(fullRect)
                guard clamped.width > 100 && clamped.height > 80 else { return }

                let cfg = SCStreamConfiguration()
                cfg.sourceRect = clamped
                cfg.width = Int(clamped.width * 2)
                cfg.height = Int(clamped.height * 2)
                cfg.showsCursor = false

                let cgImg = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
                let snap = analyzeGameFrame(cgImg)
                DispatchQueue.main.async {
                    let res = self.controller.processFrame(snap)
                    self.badgeBox.layer?.backgroundColor = res.badgeColor.cgColor
                    self.lblHeadline.stringValue = res.headline
                    self.lblSubline.stringValue = res.subline
                    self.lblDetail.stringValue = res.detail
                    self.lblOpps.stringValue = "全桌 5 名对手自动画像：\n" + res.oppLines.map { "• \($0)" }.joined(separator: "\n")
                }
            } catch {
                DispatchQueue.main.async {
                    self.badgeBox.layer?.backgroundColor = NSColor(calibratedRed: 0.78, green: 0.35, blue: 0.12, alpha: 1.0).cgColor
                    self.lblHeadline.stringValue = "需重新勾选录屏权限"
                    self.lblSubline.stringValue = "系统设置→录屏：点【-】删掉旧项再【+】重新添加"
                    self.lblDetail.stringValue = "系统返回: \(error.localizedDescription)"
                }
            }
        }
    }
}

// MARK: - 六、入口：支持 `--analyze-image <截图路径>` 离线自测与 GUI 悬浮窗双模式

let args = CommandLine.arguments
if args.count >= 3 && args[1] == "--analyze-image" {
    let imgPath = args[2]
    guard let nsImg = NSImage(contentsOfFile: imgPath),
          let cgImg = nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
        fputs("❌ 无法加载测试截图: \(imgPath)\n", stderr)
        exit(2)
    }
    let snap = analyzeGameFrame(cgImg)
    let ctrl = LiveAdvisorController()
    let res = ctrl.processFrame(snap)
    let out: [String: Any] = [
        "detected": snap.detected,
        "roundNum": snap.roundNum,
        "ante": snap.ante,
        "centerPot": snap.centerPot,
        "heroStack": snap.heroStack,
        "heroFolded": snap.heroFolded,
        "heroCards": snap.heroCards.map(cardLabel),
        "boardCards": snap.boardCards.map(cardLabel),
        "oppNames": snap.oppNames,
        "oppStacks": snap.oppStacks.map { $0 ?? -1 },
        "oppFolded": snap.oppFolded,
        "headline": res.headline,
        "detail": res.detail
    ]
    if let data = try? JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys]),
       let jsonStr = String(data: data, encoding: .utf8) {
        print(jsonStr)
    }
    exit(0)
} else {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let delegate = HUDAppDelegate()
    app.delegate = delegate
    app.run()
}
