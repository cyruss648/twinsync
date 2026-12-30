import Foundation

/// Named characters used in Netscape HTML and legacy bookmark exporters.
/// Decode exactly once. An unrecognized entity remains literal text and a
/// query separator like "&page=2" is never treated as markup.
enum BookmarkEntities {
    private static let named: [String: String] = {
        var map = [
            "amp": "&", "AMP": "&", "lt": "<", "LT": "<", "gt": ">", "GT": ">",
            "quot": "\"", "QUOT": "\"", "apos": "'", "NewLine": "\n", "Tab": "\t",
            "colon": ":", "sol": "/", "bsol": "\\", "commat": "@", "equals": "=", "num": "#",
            "lpar": "(", "rpar": ")", "period": ".", "semi": ";", "quest": "?", "percnt": "%",
            "COPY": "©", "REG": "®", "TRADE": "™", "trade": "™", "euro": "€",
            "OElig": "Œ", "oelig": "œ", "Scaron": "Š", "scaron": "š", "Yuml": "Ÿ",
            "fnof": "ƒ", "circ": "ˆ", "tilde": "˜", "thetasym": "ϑ", "upsih": "ϒ", "piv": "ϖ",
            "ensp": "\u{2002}", "emsp": "\u{2003}", "thinsp": "\u{2009}", "zwnj": "\u{200c}",
            "zwj": "\u{200d}", "lrm": "\u{200e}", "rlm": "\u{200f}", "ndash": "–", "mdash": "—",
            "lsquo": "‘", "rsquo": "’", "sbquo": "‚", "ldquo": "“", "rdquo": "”", "bdquo": "„",
            "dagger": "†", "Dagger": "‡", "bull": "•", "hellip": "…", "permil": "‰",
            "prime": "′", "Prime": "″", "lsaquo": "‹", "rsaquo": "›", "oline": "‾", "frasl": "⁄",
            "image": "ℑ", "weierp": "℘", "real": "ℜ", "alefsym": "ℵ", "larr": "←", "uarr": "↑",
            "rarr": "→", "darr": "↓", "harr": "↔", "crarr": "↵", "lArr": "⇐", "uArr": "⇑",
            "rArr": "⇒", "dArr": "⇓", "hArr": "⇔", "forall": "∀", "part": "∂", "exist": "∃",
            "empty": "∅", "nabla": "∇", "isin": "∈", "notin": "∉", "ni": "∋", "prod": "∏",
            "sum": "∑", "minus": "−", "lowast": "∗", "radic": "√", "prop": "∝", "infin": "∞",
            "ang": "∠", "and": "∧", "or": "∨", "cap": "∩", "cup": "∪", "int": "∫", "there4": "∴",
            "sim": "∼", "cong": "≅", "asymp": "≈", "ne": "≠", "equiv": "≡", "le": "≤", "ge": "≥",
            "sub": "⊂", "sup": "⊃", "nsub": "⊄", "sube": "⊆", "supe": "⊇", "oplus": "⊕",
            "otimes": "⊗", "perp": "⊥", "sdot": "⋅", "lceil": "⌈", "rceil": "⌉", "lfloor": "⌊",
            "rfloor": "⌋", "lang": "⟨", "rang": "⟩", "loz": "◊", "spades": "♠", "clubs": "♣",
            "hearts": "♥", "diams": "♦"
        ]
        func add(_ names: String, first: Int) {
            for (i, name) in names.split(whereSeparator: \.isWhitespace).enumerated() where name != "_" {
                if let scalar = UnicodeScalar(first + i) { map[String(name)] = String(scalar) }
            }
        }
        add("""
            nbsp iexcl cent pound curren yen brvbar sect uml copy ordf laquo not shy reg macr
            deg plusmn sup2 sup3 acute micro para middot cedil sup1 ordm raquo frac14 frac12 frac34 iquest
            Agrave Aacute Acirc Atilde Auml Aring AElig Ccedil Egrave Eacute Ecirc Euml Igrave Iacute Icirc Iuml
            ETH Ntilde Ograve Oacute Ocirc Otilde Ouml times Oslash Ugrave Uacute Ucirc Uuml Yacute THORN szlig
            agrave aacute acirc atilde auml aring aelig ccedil egrave eacute ecirc euml igrave iacute icirc iuml
            eth ntilde ograve oacute ocirc otilde ouml divide oslash ugrave uacute ucirc uuml yacute thorn yuml
            """, first: 160)
        add("Alpha Beta Gamma Delta Epsilon Zeta Eta Theta Iota Kappa Lambda Mu Nu Xi Omicron Pi Rho _ Sigma Tau Upsilon Phi Chi Psi Omega", first: 913)
        add("alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi omicron pi rho sigmaf sigma tau upsilon phi chi psi omega", first: 945)
        return map
    }()

    static func decode(_ bytes: ArraySlice<UInt8>) -> String {
        guard bytes.contains(38) else { return String(decoding: bytes, as: UTF8.self) }
        var result: [UInt8] = []
        result.reserveCapacity(bytes.count)
        var i = bytes.startIndex
        while i < bytes.endIndex {
            if bytes[i] == 38 {
                var end = i + 1
                while end < bytes.endIndex && end - i <= 32 && bytes[end] != 59 {
                    let b = bytes[end]
                    guard b == 35 || (48...57).contains(b) || (65...90).contains(b) || (97...122).contains(b)
                        else { break }
                    end += 1
                }
                if end < bytes.endIndex, bytes[end] == 59,
                   let decoded = value(String(decoding: bytes[(i + 1)..<end], as: UTF8.self)) {
                    result.append(contentsOf: decoded.utf8)
                    i = end + 1
                    continue
                }
            }
            result.append(bytes[i])
            i += 1
        }
        return String(decoding: result, as: UTF8.self)
    }

    private static func value(_ name: String) -> String? {
        guard name.hasPrefix("#") else { return named[name] }
        let hex = name.hasPrefix("#x") || name.hasPrefix("#X")
        guard let code = UInt32(name.dropFirst(hex ? 2 : 1), radix: hex ? 16 : 10),
              let scalar = Unicode.Scalar(code) else { return nil }
        return String(scalar)
    }
}
