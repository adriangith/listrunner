import Foundation

// Item aisles for "By aisle" arrangement (see plan.md → Arrange by aisle).
// These describe the department an *item* belongs in, unlike StoreCategory,
// which describes the retailer. Classification is on-device phrase matching
// over the item name — no retailer aisle numbers, no network calls.

enum ItemAisle: String, CaseIterable, Hashable {
    case produce
    case bakery
    case meatSeafood
    case deli
    case dairyEggs
    case frozen
    case pantry
    case snacks
    case drinks
    case healthBeauty
    case household
    case petSupplies
    case hardwareGarden
    case other

    var displayName: String {
        switch self {
        case .produce: "Produce"
        case .bakery: "Bakery"
        case .meatSeafood: "Meat & Seafood"
        case .deli: "Deli"
        case .dairyEggs: "Dairy & Eggs"
        case .frozen: "Frozen"
        case .pantry: "Pantry"
        case .snacks: "Snacks & Sweets"
        case .drinks: "Drinks"
        case .healthBeauty: "Health & Beauty"
        case .household: "Household"
        case .petSupplies: "Pet Supplies"
        case .hardwareGarden: "Hardware & Garden"
        case .other: "Other"
        }
    }

    var isReorderable: Bool { self != .other }

    // Default walking order for a supermarket. Other is pinned last.
    static var defaultOrder: [ItemAisle] { allCases }
    static var reorderableOrder: [ItemAisle] { allCases.filter(\.isReorderable) }
}

// One list's arrangement choice, stored per list ID in app preferences
// (preferences never sync, so each device arranges a shared list for itself).
enum ListArrangeMode: String, CaseIterable {
    case myOrder = "mine"
    case byAisle = "aisle"

    var displayName: String {
        switch self {
        case .myOrder: "My order"
        case .byAisle: "By aisle"
        }
    }
}

enum ItemAisleOrder {
    static let modeKeyPrefix = "aisleSortMode.v1."
    static let orderKeyPrefix = "aisleOrder.v1."

    static func modeKey(listID: UUID) -> String { modeKeyPrefix + listID.uuidString }
    static func orderKey(listID: UUID) -> String { orderKeyPrefix + listID.uuidString }

    // Saved order resolved defensively: unknown or duplicate entries are
    // dropped, Other is excluded, and any missing aisle is appended in
    // default order so future aisles slot in without reshuffling.
    static func resolvedOrder(savedRawValue: String) -> [ItemAisle] {
        var seen = Set<ItemAisle>()
        var result: [ItemAisle] = []
        for part in savedRawValue.split(separator: ",") {
            let value = String(part).trimmingCharacters(in: .whitespaces)
            if let aisle = ItemAisle(rawValue: value), aisle.isReorderable, seen.insert(aisle).inserted {
                result.append(aisle)
            }
        }
        for aisle in ItemAisle.reorderableOrder where !seen.contains(aisle) {
            result.append(aisle)
        }
        return result
    }

    static func encode(_ order: [ItemAisle]) -> String {
        order.filter(\.isReorderable).map(\.rawValue).joined(separator: ",")
    }

    static func moved(_ order: [ItemAisle], from source: IndexSet, to destination: Int) -> [ItemAisle] {
        guard !source.isEmpty, destination >= 0, destination <= order.count,
              source.allSatisfy({ order.indices.contains($0) }) else { return order }
        var copy = order
        copy.move(fromOffsets: source, toOffset: destination)
        return copy
    }
}

enum ItemAisleClassifier {
    // Longest word-boundary phrase match wins, so "frozen peas" is Frozen
    // rather than Produce and "tomato sauce" is Pantry rather than Produce.
    // Ties break by default aisle order, then phrase text: fully deterministic.
    static func aisle(forItemNamed name: String) -> ItemAisle {
        matchedPhrase(in: name)?.aisle ?? .other
    }

    static func matchedPhrase(in name: String) -> (aisle: ItemAisle, phrase: String)? {
        let padded = " " + normalized(name) + " "
        guard padded.trimmingCharacters(in: .whitespaces) != "" else { return nil }
        for candidate in sortedPhrases where padded.contains(" " + candidate.phrase + " ") {
            return candidate
        }
        return nil
    }

    static func normalized(_ text: String) -> String {
        let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive],
                                  locale: Locale(identifier: "en_US_POSIX"))
        let words = folded.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        return words.joined(separator: " ")
    }

    private static let aisleIndex: [ItemAisle: Int] = Dictionary(
        uniqueKeysWithValues: ItemAisle.allCases.enumerated().map { ($0.element, $0.offset) })

    private static let sortedPhrases: [(aisle: ItemAisle, phrase: String)] = {
        var candidates: [(aisle: ItemAisle, phrase: String)] = []
        for (aisle, phrases) in phraseTable {
            var seen = Set<String>()
            for phrase in phrases {
                for variant in variants(of: normalized(phrase)) where seen.insert(variant).inserted {
                    candidates.append((aisle, variant))
                }
            }
        }
        return candidates.sorted { lhs, rhs in
            if lhs.phrase.count != rhs.phrase.count { return lhs.phrase.count > rhs.phrase.count }
            let li = aisleIndex[lhs.aisle] ?? 0, ri = aisleIndex[rhs.aisle] ?? 0
            if li != ri { return li < ri }
            return lhs.phrase < rhs.phrase
        }
    }()

    // The phrase itself plus common plural/singular variants of its last word.
    private static func variants(of phrase: String) -> [String] {
        guard !phrase.isEmpty else { return [] }
        let words = phrase.split(separator: " ").map(String.init)
        guard let last = words.last else { return [phrase] }
        var forms: [String] = []
        func add(_ form: String) { if !form.isEmpty, !forms.contains(form) { forms.append(form) } }
        add(last)
        if last.hasSuffix("ies"), last.count > 3 {
            add(String(last.dropLast(3)) + "y")
        } else if last.hasSuffix("s"), last.count > 1 {
            add(String(last.dropLast()))
        } else {
            add(last + "s")
            if last.hasSuffix("y"), last.count > 1, !"aeiou".contains(last.dropLast().last!) {
                add(String(last.dropLast()) + "ies")
            }
            if last.hasSuffix("ch") || last.hasSuffix("sh") || last.hasSuffix("x")
                || last.hasSuffix("z") || last.hasSuffix("o") {
                add(last + "es")
            }
        }
        let head = words.dropLast().joined(separator: " ")
        return forms.map { head.isEmpty ? $0 : head + " " + $0 }
    }

    private static let phraseTable: [(ItemAisle, [String])] = [
        (.produce, [
            "apple", "banana", "orange", "lemon", "lime", "grapefruit", "mango", "pineapple",
            "kiwifruit", "kiwi", "pear", "peach", "plum", "cherry", "grape", "strawberry",
            "raspberry", "blueberry", "blackberry", "boysenberry", "berries", "melon",
            "watermelon", "rockmelon", "cantaloupe", "avocado", "tomato", "potato",
            "sweet potato", "onion", "red onion", "brown onion", "spring onion", "shallot",
            "garlic", "ginger", "turmeric root", "carrot", "broccoli", "broccolini",
            "cauliflower", "cabbage", "lettuce", "iceberg lettuce", "cos lettuce", "spinach",
            "baby spinach", "kale", "silverbeet", "chard", "cucumber", "zucchini",
            "courgette", "capsicum", "bell pepper", "eggplant", "aubergine", "mushroom",
            "portobello mushroom", "swiss brown mushroom", "button mushroom", "corn cob",
            "sweet corn", "corn", "baby corn", "snow pea", "sugar snap pea", "green beans",
            "runner beans", "chilli", "jalapeno", "herbs", "basil", "flat leaf parsley",
            "parsley", "coriander", "cilantro", "mint leaves", "rosemary", "thyme",
            "chives", "dill", "sage", "tarragon", "salad", "mixed salad", "garden salad",
            "rocket leaves", "arugula", "beetroot", "parsnip", "turnip", "swede",
            "rutabaga", "pumpkin", "butternut pumpkin", "squash", "leek", "celery",
            "asparagus", "artichoke", "okra", "radicchio", "endive", "witlof",
            "chicory", "fennel", "radish", "daikon", "bok choy", "choy sum", "wombok",
            "napa cabbage", "snow peas", "peas", "broad beans", "coconut", "fig",
            "persimmon", "quince", "rhubarb", "passionfruit", "pawpaw", "papaya",
            "lychee", "rambutan", "durian", "jackfruit", "plantain", "taro", "yam",
            "cassava", "ginger root", "lemongrass", "kaffir lime", "curry leaves",
            "edamame", "sprouts", "bean sprouts", "alfalfa sprouts", "microgreens",
            "fresh fruit", "fresh vegetables", "vegetables", "fruit salad",
        ]),
        (.bakery, [
            "bread loaf", "loaf of bread", "white bread", "wholemeal bread", "wholegrain bread",
            "multigrain bread", "sourdough", "rye bread", "bread roll", "dinner roll",
            "hot cross bun", "fruit bun", "bread bun", "hamburger bun", "ciabatta",
            "baguette", "focaccia", "pita bread", "pita pocket", "tortilla", "wrap",
            "sandwich wrap", "crumpet", "english muffin", "croissant", "brioche",
            "bagel", "scone", "lamington", "banana bread", "fruit loaf", "garlic bread loaf",
            "fresh bread", "bread", "loaf", "rolls", "buns", "bun", "donut", "doughnut",
            "pastry", "meat pie", "fruit pie", "apple pie", "pecan pie", "pumpkin pie",
            "cheesecake", "carrot cake", "birthday cake", "sponge cake",
        ]),
        (.meatSeafood, [
            "chicken breast", "chicken thigh", "chicken drumstick", "whole chicken",
            "chicken wing", "chicken mince", "beef mince", "beef steak", "rump steak",
            "sirloin steak", "t bone steak", "lamb chop", "lamb leg", "lamb shoulder",
            "pork chop", "pork loin", "pork belly", "pork ribs", "beef ribs", "brisket",
            "corned beef silverside", "silverside", "veal", "duck breast", "whole duck",
            "turkey breast", "whole turkey", "mince", "steak", "schnitzel", "bacon",
            "streaky bacon", "rasher", "sausage", "beef strips", "stir fry beef",
            "stir fry chicken", "chicken", "beef", "pork", "lamb", "turkey", "duck",
            "salmon fillet", "salmon steak", "tuna steak", "white fish", "fish fillet",
            "barramundi", "snapper", "cod", "haddock", "ling", "flathead", "whiting",
            "kingfish", "trevally", "mackerel", "sardine", "anchovy", "prawn", "shrimp",
            "crab", "lobster", "yabbie", "marron", "oyster", "mussel", "pipi", "scallop",
            "squid", "calamari", "octopus", "cuttlefish", "fish", "salmon", "tuna",
            "seafood", "smoked fish",
        ]),
        (.deli, [
            "antipasto", "sliced ham", "ham slices", "deli ham", "smoked salmon",
            "rotisserie chicken", "sliced turkey", "sliced chicken", "sliced beef",
            "salami", "prosciutto", "pepperoni", "mortadella", "pastrami", "capicola",
            "bresaola", "chorizo", "pate", "terrine", "rillette", "hummus", "hommos",
            "tzatziki", "guacamole tub", "spinach dip", "french onion dip", "dips",
            "olives", "marinated olives", "pickles", "pickled onions", "pickled jalapenos",
            "sauerkraut", "kimchi", "coleslaw", "potato salad tub", "pasta salad tub",
            "egg salad", "tuna salad tub", "deli counter", "charcuterie", "cheese platter",
            "meat platter", "ham", "dip",
        ]),
        (.dairyEggs, [
            "cottage cheese", "cream cheese", "thickened cream", "pure cream", "sour cream",
            "whipped cream", "fresh custard", "creme fraiche", "mascarpone", "ricotta",
            "mozzarella", "cheddar cheese", "tasty cheese", "parmesan", "parmigiano",
            "feta", "brie", "camembert", "gouda", "edam", "swiss cheese", "gruyere",
            "halloumi", "paneer", "string cheese", "cheese slices", "shredded cheese",
            "grated cheese", "cheese", "yoghurt", "yogurt", "greek yoghurt", "greek yogurt",
            "kefir", "quark", "buttermilk", "milk bottle", "full cream milk", "whole milk",
            "skim milk", "long life milk", "uht milk", "evaporated milk carton",
            "oat milk", "almond milk", "soy milk", "rice milk",
            "butter", "salted butter", "unsalted butter", "margarine", "spreadable butter",
            "ghee", "cream", "custard", "eggs", "egg dozen", "free range eggs",
            "cage free eggs", "brown eggs", "white eggs", "milk", "egg",
        ]),
        (.frozen, [
            "frozen peas", "frozen corn", "frozen mixed vegetables", "frozen vegetables",
            "frozen chips", "frozen hot chips", "frozen fries", "potato wedges",
            "frozen wedges", "ice cream", "icecream", "gelato", "sorbet", "frozen yoghurt",
            "frozen banana", "frozen berries", "frozen mango", "frozen fruit",
            "frozen pizza", "pizza", "garlic bread", "puff pastry sheet", "puff pastry",
            "filo pastry", "shortcrust pastry", "dumpling", "gyoza", "wonton",
            "dim sim", "spring roll", "sausage roll", "party pie", "hot chips",
            "frozen pie", "frozen fish", "fish fingers", "fish sticks", "crab stick",
            "hash brown", "tater tot", "crumbed chicken",
            "popcorn chicken", "nugget", "chicken nuggets", "ice cube", "ice cubes",
            "ice", "frozen",
        ]),
        (.pantry, [
            "baked beans", "canned beans", "canned tomatoes", "diced tomatoes",
            "crushed tomatoes", "tomato passata", "passata", "tomato paste",
            "tinned tomatoes", "canned tuna", "tinned tuna", "canned salmon",
            "canned sardines", "canned corn", "canned peas", "creamed corn",
            "coconut milk", "coconut cream", "coconut yoghurt", "evaporated milk",
            "condensed milk", "sweetened condensed milk", "carnation milk",
            "plain flour", "self raising flour", "self raising", "wholemeal flour",
            "gluten free flour", "corn flour", "cornflour", "tapioca flour", "flour",
            "brown sugar", "caster sugar", "raw sugar", "icing sugar", "demerara sugar",
            "sugar", "baking powder", "baking soda", "bicarb soda", "yeast", "instant yeast",
            "oats", "rolled oats", "steel cut oats", "porridge oats", "porridge",
            "breakfast cereal", "cornflakes", "wheat biscuits", "weet bix", "weetbix",
            "muesli", "granola", "rice bubbled cereal", "puffed rice", "cereal",
            "basmati rice", "jasmine rice", "arborio rice", "risotto rice", "brown rice",
            "wild rice", "red rice", "black rice", "sushi rice", "paella rice", "rice",
            "quinoa", "bulgur", "burghul", "couscous", "polenta", "sago", "tapioca",
            "penne", "spaghetti", "fettuccine", "linguine", "rigatoni", "fusilli",
            "farfalle", "orecchiette", "conchiglie", "shell pasta",
            "macaroni", "spiral pasta", "ziti", "pappardelle", "tagliatelle",
            "angel hair pasta", "lasagne sheet", "lasagne sheets", "cannelloni",
            "gnocchi", "orzo", "risoni", "cous cous", "pasta", "egg noodles",
            "rice noodles", "rice noodle", "ramen noodle", "instant noodles",
            "udon noodle", "soba noodle", "vermicelli", "glass noodles", "noodles",
            "lentil", "red lentils", "green lentils", "brown lentils", "beans", "chickpea",
            "cannellini bean", "kidney bean", "black bean", "butter bean",
            "olive oil", "extra virgin olive oil", "coconut oil", "vegetable oil",
            "canola oil", "sunflower oil", "grapeseed oil", "sesame oil", "peanut oil",
            "avocado oil", "macadamia oil", "rice bran oil", "cooking spray",
            "balsamic vinegar", "red wine vinegar", "white wine vinegar", "apple cider vinegar",
            "rice vinegar", "seasoned rice vinegar", "malt vinegar", "vinegar",
            "soy sauce", "light soy sauce", "dark soy sauce", "tamari", "fish sauce",
            "oyster sauce", "hoisin sauce", "plum sauce", "chilli sauce", "sriracha",
            "sweet chilli sauce", "hot sauce", "tabasco", "ketchup", "tomato ketchup",
            "tomato sauce", "barbecue sauce", "bbq sauce", "worcestershire sauce",
            "mustard", "dijon mustard", "wholegrain mustard", "hot english mustard",
            "mayonnaise", "mayo", "aioli", "relish", "corn relish", "chutney",
            "mango chutney", "tomato relish", "pickle relish", "salsa",
            "jam", "strawberry jam", "apricot jam", "raspberry jam", "marmalade",
            "honey", "maple syrup", "golden syrup", "agave syrup", "rice malt syrup",
            "peanut butter", "almond butter", "cashew butter", "tahini",
            "vegemite", "marmite", "nutella", "chocolate spread", "hazelnut spread",
            "stock cube", "stock powder", "chicken stock", "beef stock",
            "vegetable stock", "fish stock", "chicken broth", "beef broth",
            "vegetable broth", "bone broth", "gravy mix", "breadcrumbs", "panko crumb",
            "panko breadcrumb", "crumb", "cocoa powder", "drinking chocolate powder",
            "cake mix", "brownie mix", "pancake mix", "muffin mix", "sponge mix",
            "vanilla essence", "vanilla extract", "rosewater", "orange blossom water",
            "food colouring", "food coloring", "gelatine", "agar agar",
            "dried apricot", "dried mango", "dried apple", "raisin", "sultana",
            "currant", "dried cranberry", "dried cherry", "prune", "dates",
            "almond", "walnut", "cashew", "pecan", "hazelnut", "pistachio",
            "macadamia", "brazil nut", "pine nut", "peanut", "desiccated coconut",
            "coconut flake", "shredded coconut", "chia seed", "flaxseed", "linseed",
            "sunflower seed", "pumpkin seed", "sesame seed", "poppy seed", "hemp seed",
            "trail mix", "miso paste", "miso", "gochujang", "doenjang", "dashi",
            "curry paste", "red curry paste", "green curry paste", "yellow curry paste",
            "massaman curry paste", "panang curry paste", "laksa paste", "tom yum paste",
            "taco shell", "taco seasoning", "burrito bowl kit", "falafel mix",
            "canned", "tin of", "can of",
        ]),
        (.snacks, [
            "potato chip", "corn chip", "tortilla chip", "nacho chip", "rice cracker",
            "water cracker", "cracker", "chips", "biscuit", "cookie", "choc chip cookie",
            "shortbread biscuit", "digestive biscuit", "tim tam", "rice bubbled snack bar",
            "chocolate bar", "chocolate block", "dark chocolate", "milk chocolate",
            "white chocolate", "yoghurt coated chocolate", "chocolate", "lolly", "lollies",
            "wine gum", "jelly bean", "gummy bear", "sour candy", "candy", "sweets",
            "mint", "breath mint", "chewing gum", "chewinggum", "bubble gum", "gum",
            "popcorn", "pretzel", "beef jerky", "jerky", "biltong", "pork crackle",
            "protein bar", "cereal bar", "muesli bar", "granola bar", "fruit bar",
            "mixed nuts snack", "roasted nuts", "salted nuts", "honey roasted nuts",
            "marshmallow", "nougat", "fudge", "licorice", "liquorice", "rock candy",
            "hard candy", "toffee", "caramel filled chocolate", "rum balls",
        ]),
        (.drinks, [
            "orange juice", "apple juice", "pineapple juice", "tropical juice",
            "fruit juice", "juice box", "juice", "soft drink", "soda can", "cola", "coke",
            "pepsi", "lemonade", "ginger beer drink", "tonic water", "soda water",
            "sparkling water", "mineral water", "spring water", "coconut water",
            "bottled water", "still water", "iced tea", "iced coffee", "iced chocolate",
            "kombucha", "energy drink", "sports drink", "electrolyte drink",
            "protein shake", "cordial", "fruit squash", "squash drink",
            "green tea bag", "black tea bag", "chamomile tea", "peppermint tea",
            "herbal tea", "tea bag", "loose leaf tea", "tea", "coffee bean",
            "ground coffee", "instant coffee", "coffee pod", "coffee capsule", "coffee",
            "hot chocolate drink", "drinking chocolate", "milo", "ovaltine",
            "beer", "wine bottle", "red wine", "white wine", "rose wine", "champagne",
            "prosecco", "cider bottle", "alcoholic cider", "vodka", "gin bottle",
            "whiskey bottle", "whisky", "rum bottle", "tequila", "brandy", "liqueur",
            "pre mixed drinks", "premix", "hard seltzer", "seltzer drink",
        ]),
        (.healthBeauty, [
            "shampoo", "conditioner hair", "hair conditioner", "body wash", "shower gel",
            "hand soap", "bar soap", "liquid soap", "soap", "moisturiser", "moisturizer",
            "sunscreen", "sun block", "spf sunscreen", "toothpaste", "toothbrush",
            "electric toothbrush", "dental floss", "mouthwash", "deodorant", "antiperspirant",
            "perfume", "cologne", "aftershave", "shaving cream", "shaving gel", "razor",
            "disposable razor", "makeup", "make up", "lipstick", "lip gloss", "foundation makeup",
            "mascara", "eyeliner", "eye shadow", "blusher", "nail polish", "nail polish remover",
            "face wash", "facial cleanser", "cleanser", "toner face", "face serum",
            "skin serum", "hair serum", "vitamin", "multivitamin", "supplement",
            "fish oil capsule", "probiotic", "magnesium supplement", "zinc supplement",
            "paracetamol", "ibuprofen", "aspirin", "painkiller", "pain relief",
            "antiseptic cream", "antiseptic liquid", "bandage", "adhesive plaster",
            "plaster bandage", "cotton bud", "cotton wool", "sanitary pad", "tampon",
            "panty liner", "nappy rash cream", "baby powder", "baby wipes", "baby wipe",
            "nappies", "nappy", "diapers", "tea tree oil", "cocoa butter",
            "hand sanitiser", "hand sanitizer", "sunscreen lotion",
        ]),
        (.household, [
            "laundry detergent", "washing powder", "washing liquid", "laundry liquid",
            "fabric softener", "stain remover", "bleach bottle", "household bleach", "bleach",
            "disinfectant spray", "disinfectant", "all purpose cleaner", "glass cleaner",
            "floor cleaner", "oven cleaner", "bathroom cleaner", "kitchen cleaner",
            "drain cleaner", "dishwashing liquid", "dishwasher tablet", "dishwasher powder",
            "dishwashing powder", "rinse aid", "scrubbing sponge", "sponge", "scourer",
            "microfibre cloth", "cleaning cloth", "tea towel", "paper towel",
            "kitchen paper towel", "toilet paper", "toilet roll", "toilet rolls", "facial tissue",
            "tissue box", "bin bag", "rubbish bag", "trash bag", "garbage bag",
            "cling wrap", "cling film", "glad wrap", "aluminium foil", "aluminum foil",
            "tin foil", "baking paper", "greaseproof paper", "wipe", "surface wipe",
            "battery", "aa battery", "aaa battery", "light bulb", "lightbulb", "led bulb",
            "candle", "matchbox", "matches", "lighter", "clothes peg", "peg for clothes",
            "coat hanger", "teatowel", "dish cloth", "floor mop cloth", "vacuum bag",
            "mothball", "insect spray", "fly spray", "ant spray", "pest spray",
            "storage container", "storage box", "plastic storage container",
            "washing up liquid", "dish soap liquid", "detergent powder", "cleaning spray",
            "bleach spray", "toilet cleaner", "toilet bowl cleaner", "lime scale remover",
            "household cleaning", "cleaning products",
        ]),
        (.petSupplies, [
            "dog food", "puppy food", "cat food", "kitten food", "pet food", "dry dog food",
            "wet dog food", "dry cat food", "wet cat food", "dog treat", "cat treat",
            "dog biscuit", "cat biscuit", "cat litter", "kitty litter", "dog toy",
            "cat toy", "pet toy", "pet shampoo", "dog shampoo", "catnip", "bird seed",
            "fish food pellet", "fish food", "aquarium filter", "aquarium gravel",
            "dog lead", "dog leash", "cat collar", "dog collar", "pet bed", "dog bed",
            "poo bag", "dog poo bag", "pet supplies",
        ]),
        (.hardwareGarden, [
            "hammer", "screwdriver set", "screwdriver", "cordless drill", "drill bit",
            "power drill", "nail", "screw pack", "screws", "bolt", "wall plug", "rawplug",
            "paint tin", "tin of paint", "paint can", "exterior paint", "interior paint", "paint",
            "paint roller", "paintbrush", "paint brush", "drop sheet", "sandpaper",
            "wood glue", "super glue", "epoxy glue", "duct tape", "electrical tape",
            "masking tape", "gaffa tape", "garden hose", "hose reel", "soaker hose",
            "potted plant", "pot plant", "garden plant", "seedling", "garden seed",
            "packet of seeds", "potting mix", "garden soil", "top soil", "mulch bag",
            "lawn fertiliser", "garden fertiliser", "fertiliser", "fertilizer",
            "lawn mower", "whipper snipper", "line trimmer", "hedge trimmer",
            "secateurs", "pruning shear", "loppers", "shovel", "spade", "garden fork",
            "hand rake", "rake", "hoe", "watering can", "garden hose fitting",
            "broom", "dustpan", "mop bucket", "garden tool", "tools for garden",
            "plants", "seed packet", "tomato stake", "garden stake", "plant tie",
            "weed killer", "garden spray", "pesticide for garden",
        ]),
    ]
}
