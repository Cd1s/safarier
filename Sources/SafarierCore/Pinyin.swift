import Foundation

/// Readings of Chinese characters without tones, as people type them.
struct Pinyin {
    private var known: [Character: [[UInt32]]] = [:]

    /// The system gives one reading per character, regardless of the word: 银行 becomes "yin xing" and 重庆
    /// "zhong qing". These are the characters with several common readings that turn up in names, all readings listed.
    private static let several: [Character: [String]] = {
        let table = """
        艾 ai yi|伯 bo bai|柏 bai bo|薄 bo bao|便 bian pian|泊 bo po|参 can shen cen|藏 cang zang|曾 zeng ceng|差 cha chai|查 cha zha
        长 chang zhang|朝 chao zhao|车 che ju|称 cheng chen|盛 sheng cheng|匙 chi shi|重 zhong chong|臭 chou xiu|传 chuan zhuan
        单 dan shan|弹 dan tan|得 de dei|的 de di|地 di de|调 diao tiao|都 du dou|度 du duo|囤 tun dun|恶 e wu|番 fan pan|佛 fo fu
        否 fou pi|给 gei ji|龟 gui jun qiu|莞 guan wan|还 hai huan|行 xing hang|和 he huo|合 he ge|会 hui kuai|贾 jia gu|见 jian xian
        降 jiang xiang|强 qiang jiang|角 jiao jue|校 xiao jiao|觉 jue jiao|解 jie xie|劲 jin jing|咖 ka ga|卡 ka qia|壳 ke qiao
        乐 le yue|勒 le lei|了 le liao|六 liu lu|陆 lu liu|露 lu lou|率 lü shuai|落 luo la lao|脉 mai mo|没 mei mo|模 mo mu|秘 mi bi
        弄 nong long|屏 ping bing|朴 pu piao|奇 qi ji|茄 qie jia|仇 chou qiu|区 qu ou|圈 quan juan|色 se shai|厦 sha xia|杉 shan sha
        什 shen shi|省 sheng xing|识 shi zhi|似 si shi|说 shuo shui|宿 su xiu|拓 tuo ta|尾 wei yi|尉 wei yu|吓 xia he|系 xi ji
        洗 xi xian|巷 xiang hang|血 xue xie|殷 yin yan|员 yuan yun|粘 zhan nian|着 zhe zhao zhuo|种 zhong chong|属 shu zhu|琢 zhuo zuo
        翟 zhai di|择 ze zhai|咽 yan ye|钥 yao yue|熟 shu shou|谁 shui shei|剥 bo bao|削 xiao xue|颤 chan zhan|澄 cheng deng
        長 chang zhang|樂 le yue|單 dan shan|彈 dan tan|傳 chuan zhuan|調 diao tiao|會 hui kuai|還 hai huan|覺 jue jiao|車 che ju
        陸 lu liu|殼 ke qiao|區 qu ou|廈 sha xia|見 jian xian|強 qiang jiang|參 can shen cen|說 shuo shui|稱 cheng chen
        """
        var out: [Character: [String]] = [:]
        for entry in table.split(whereSeparator: { $0 == "|" || $0 == "\n" }) {
            let parts = entry.split(separator: " ").map(String.init)
            if let character = parts.first?.first { out[character] = Array(parts.dropFirst()) }
        }
        return out
    }()

    mutating func syllables(of character: Character) -> [[UInt32]] {
        if let cached = known[character] { return cached }
        let readings = Self.several[character] ?? Self.systemReading(of: character).map { [$0] } ?? []
        var out: [[UInt32]] = []
        for reading in readings.flatMap(Self.spellings) {
            let scalars = reading.unicodeScalars.map(\.value)
            if !out.contains(scalars) { out.append(scalars) }
        }
        known[character] = out
        return out
    }

    private static func systemReading(of character: Character) -> String? {
        String(character).applyingTransform(.mandarinToLatin, reverse: false)
    }

    /// Keyboards have no ü: input methods take v, passports write u or yu.
    private static func spellings(of reading: String) -> [String] {
        let decomposed = reading.lowercased().decomposedStringWithCanonicalMapping
        let hasUmlaut = decomposed.unicodeScalars.contains { $0.value == 0x308 }
        var plain = ""
        for scalar in decomposed.unicodeScalars where (0x61...0x7A).contains(scalar.value) {
            plain.unicodeScalars.append(scalar)
        }
        guard !plain.isEmpty else { return [] }
        guard hasUmlaut else { return [plain] }
        return [plain, plain.replacingOccurrences(of: "u", with: "v"), plain.replacingOccurrences(of: "u", with: "yu")]
    }
}
