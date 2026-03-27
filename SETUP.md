# mypwdtool — Guide de mise en place Xcode

## Structure des fichiers générés

```
mypwdtool/
├── App/
│   └── mypwdtoolApp.swift          # Point d'entrée @main, RootView
├── Models/
│   └── Entry.swift                 # Entry, PasswordHistoryEntry, AppSettings, SortOption
├── Crypto/
│   └── CryptoManager.swift         # AES-256-GCM, PBKDF2-SHA256, re-chiffrement
├── Database/
│   └── DatabaseManager.swift       # SQLite (libsqlite3), iCloud Drive path
├── Services/
│   ├── MasterPasswordManager.swift # Clé en RAM, expiration, changement de MDP
│   ├── PasswordGenerator.swift     # Générateur aléatoire (14-18 chars)
│   └── CSVImporter.swift           # Import CSV des identifiants
├── ViewModels/
│   ├── EntryListViewModel.swift    # Liste filtrée/triée, delete, CSV import
│   └── EntryDetailViewModel.swift  # Formulaire, chiffrement/déchiffrement, copie
├── Views/
│   ├── EntryListView.swift         # NavigationSplitView, recherche, tri, toolbar
│   ├── EntryDetailView.swift       # Formulaire login/carte, historique, générateur
│   ├── MasterPasswordView.swift    # Premier lancement + déverrouillage
│   └── SettingsView.swift          # Expiration, changement de MDP, à propos
└── Resources/
    ├── Info.plist                  # iCloud ubiquity container
    └── mypwdtool.entitlements      # iCloud + sandbox entitlements
```

## Création du projet Xcode

### 1. Nouveau projet multiplateforme

1. Xcode → **File > New > Project**
2. Choisir **Multiplatform > App**
3. Nom du produit : `mypwdtool`
4. Bundle Identifier : `com.VOTRE_NOM.mypwdtool`
5. Interface : **SwiftUI** — Language : **Swift**
6. Décocher « Include Tests » si vous voulez aller vite

### 2. Ajouter les fichiers sources

1. Supprimer les fichiers générés automatiquement par Xcode (`ContentView.swift`, `mypwdtoolApp.swift`)
2. **Glisser** le dossier `mypwdtool/` dans le projet Xcode (cocher « Copy items if needed »)

### 3. Lier libsqlite3

1. Sélectionner la cible (target) dans Xcode
2. **Build Phases > Link Binary With Libraries**
3. Cliquer **+** et ajouter `libsqlite3.tbd`

### 4. Activer iCloud

1. Target → **Signing & Capabilities**
2. Cliquer **+ Capability** → **iCloud**
3. Cocher **iCloud Documents**
4. L'identifiant de container sera `iCloud.com.VOTRE_NOM.mypwdtool`
5. Assigner le fichier `mypwdtool.entitlements` comme entitlement file de la cible

### 5. Info.plist

Remplacer l'Info.plist généré par Xcode par celui du dossier `Resources/`,
**ou** ajouter manuellement la clé `NSUbiquitousContainers` avec votre bundle ID.

### 6. Minimum Deployment Target

- iOS : **17.0+** (NavigationSplitView, `.formStyle(.grouped)`)
- macOS : **14.0+** (Sonoma)

---

## Architecture technique

| Composant | Choix | Raison |
|-----------|-------|--------|
| Chiffrement | AES-256-GCM (CryptoKit) | Authentifié, intégré iOS/macOS |
| Dérivation de clé | PBKDF2-SHA256, 100 000 iter. | Standard NIST, CommonCrypto intégré |
| Sel PBKDF2 | 32 bytes aléatoires, stockés en clair dans SQLite | Le sel n'est pas secret |
| Vérification MDP | Token chiffré connu déchiffré au login | Jamais le MDP stocké |
| Base de données | SQLite via libsqlite3 (raw C API) | Zéro dépendance externe |
| Sync iCloud | `NSUbiquitousContainer` (iCloud Drive) | Même fichier .sqlite sur tous appareils |
| Clé en RAM | `SymmetricKey` dans `MasterPasswordManager` | Effacée au lock/expiration |

## Sécurité : points clés

- Le **mot de passe maître n'est jamais stocké** (ni en clair, ni haché).
- La **clé AES** dérivée n'est stockée que **en RAM**, et effacée au verrouillage.
- Seuls les champs **mot de passe, note, numéro de carte, CVV** sont chiffrés.
- Le nom d'entrée, l'identifiant, le site web, les dates restent en clair pour permettre la recherche.
- Un **changement de mot de passe maître** re-chiffre atomiquement toute la base (transaction SQLite).
- L'historique des mots de passe est stocké chiffré avec la même clé.

## Format CSV d'import

```
name,username,password,note,password_history
GitHub,monlogin,monmdp,compte perso,ancienmdp1;ancienmdp2
```

- Seule la colonne `name` est obligatoire
- `password_history` contient les anciens mots de passe séparés par `;`
- Encodage : UTF-8
