import Foundation

/// Virage du guidage à pied (NavGuide.swift) : symbole et phrase, comme « Prendre à droite sur Rue Robert Schumann ».
/// `key` est la direction d'OSRM : left, slight left, sharp left, right, slight right, sharp right, uturn, straight, roundabout.
func turnSymbol(_ key: String) -> String {
    switch key {
    case "left": return "arrow.turn.up.left"
    case "right": return "arrow.turn.up.right"
    case "slight left": return "arrow.up.left"
    case "slight right": return "arrow.up.right"
    case "sharp left": return "arrow.turn.down.left"
    case "sharp right": return "arrow.turn.down.right"
    case "uturn": return "arrow.uturn.down"
    case "roundabout": return "arrow.triangle.turn.up.right.circle"
    default: return "arrow.up"
    }
}

func turnSentence(_ key: String, street: String?) -> String {
    let verb: String
    switch key {
    case "left": verb = "Prendre à gauche"
    case "right": verb = "Prendre à droite"
    case "slight left": verb = "Prendre légèrement à gauche"
    case "slight right": verb = "Prendre légèrement à droite"
    case "sharp left": verb = "Tourner franchement à gauche"
    case "sharp right": verb = "Tourner franchement à droite"
    case "uturn": verb = "Faire demi-tour"
    case "roundabout": verb = "Prendre le rond-point"
    default: verb = "Continuer tout droit"
    }
    guard let street, !street.isEmpty else { return verb }
    return "\(verb) sur \(street)"
}
