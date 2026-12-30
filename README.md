# GitHub Folder Uploader (bina drag-drop, bina 25 MB tension)

## Problem kya thi?

GitHub website (browser) pe drag-and-drop se upload karne par **ek file ka limit 25 MB** hota hai.
Aapke paas 100 MB ke 10 PDFs (10-20 MB each) hain, to browser se baar-baar manually daalna padta hai.

**Asli baat:** 25 MB limit sirf browser ke drag-drop ki hai. GitHub ko git/API se bhejo to **per file 100 MB tak** allowed hai
(50 MB se upar GitHub warning deta hai, par upload ho jata hai). 100 MB se badi file ke liye Git LFS chahiye.

Ye folder me 2 cheezein hain:

| File | Kaam |
|---|---|
| `Upload-ToGitHub.bat` | Double-click karo, bas prompts follow karo (sabse easy) |
| `Upload-ToGitHub.ps1` | Asli script (PowerShell, Windows me pehle se hota hai, kuch install nahi karna) |

## Ye script kya karti hai?

1. Aap apne local drive se **ek folder select karte ho** (GUI folder picker khulta hai).
2. Script us folder ki **saari files (sub-folders ke saath) utha leti hai**.
3. Aapke GitHub repo ke **specific folder** me sab files **ek hi commit me** chali jaati hain.
4. Jo files pehle se repo me same content ke saath hain, wo **skip** ho jaati hain (dobara chalane pe duplicate commit nahi banta).
5. Repo ki baaki files delete nahi hoti, sirf add/update hota hai.
6. **Token sirf ek hi baar poochha jata hai** - wo current session me yaad rehta hai aur aapke PC pe **encrypted** save ho jata hai (`%APPDATA%\Upload-ToGitHub\token.dat`, Windows DPAPI - sirf aapka Windows user hi padh sakta hai). Agli baar script khud use kar legi.
7. **Upload ke baad:** script poochhegi `[A] Haan - aur upload karo` / `[X] Nahi - band karo`. `A` dabao to naya folder / repo / target folder select karo, token dobara nahi maangega.
8. **Upload kaise hota hai:** agar PC pe `git` installed hai (aapke PC pe hai) to script repo ka **blob-less (partial) clone** karti hai - sirf commits aur folder structure download hota hai (kuch MB), repo ki purani PDFs download nahi hoti. Phir aapki files copy karke ek commit banati hai aur `git push` kar deti hai - ye ek hi request hai isliye fast hai aur GitHub ke API rate-limit ("Whoa there!") se nahi takrati. Network problem (DNS fail / connection drop) pe clone aur push **3 baar tak retry** hote hain. `git` na ho to (ya `-UseApi` do to) purana GitHub API method use hota hai (usme retry + waiting add hai).

## One-time setup: GitHub Token banana (classic - sabse easy)

1. GitHub pe login karo (jis account ka repo hai usi se)
2. Browser me kholo: **`https://github.com/settings/tokens/new`** ("New personal access token (classic)" page)
3. Form bharo:
   - **Note:** `folder-uploader`
   - **Expiration:** `30 days`
   - **Select scopes:** sabse pehla checkbox **`repo`** tick karo ("Full control of private repositories"). Aur kuch nahi.
4. **Generate token** -> token copy kar lo (`ghp_...`). Ye token sirf ek baar dikhta hai.

> Fine-grained token bhi chalega (Settings -> Developer settings -> Personal access tokens -> Fine-grained tokens): Repository access me **Only select repositories** -> apna repo select karo, aur **Repository permissions -> Contents = Read and write** karo. Classic me sirf `repo` tick karna hota hai isliye wo easy hai.

> Note: Agar aap `.github/workflows/` ke andar files upload kar rahe ho to classic token me `workflow` scope bhi tick karo (fine-grained me Workflows: Read and write). Normal PDFs/images ke liye `repo` kaafi hai.

> Repo GitHub pe pehle se bana hona chahiye (README ke saath bhi chalega, bilkul khaali repo bhi chalega).

## Use kaise karein (sabse easy tarika)

1. `Upload-ToGitHub.bat` pe **double-click** karo.
2. **Folder picker** khulega -> apna PDFs wala folder select karo -> OK.
3. **Repo** poochhega -> `owner/repo` ya full URL paste karo
   (e.g. `myname/my-notes` ya `https://github.com/myname/my-notes`).
4. **Target folder** poochhega -> repo ke andar ka folder, e.g. `7TH CLASS/SCIENCE`
   (khaali chhod ke Enter = repo ke root me upload hoga).
   Folder wala GitHub URL bhi paste kar sakte ho, e.g. `https://github.com/owner/repo/tree/main/7TH%20CLASS` -> script khud `7TH CLASS` nikal legi.
5. **Token** maangega (sirf pehli baar) -> token paste karo (screen pe dikhega nahi) -> Enter.
   Token encrypted save ho jayega, agli baar nahi poochhega.
6. Script files upload karegi, progress dikhayegi, aur last me commit + link de degi.
7. Ab poochhega: **`[A] Haan - aur upload karo`** ya **`[X] Nahi - band karo`**.
   - `A` + Enter = naya folder / repo / target folder select karo, upload dobara (token nahi maangega)
   - `X` + Enter = script band

Token badalna / hatana ho to: `Upload-ToGitHub.bat -ResetToken` chalao, ya `%APPDATA%\Upload-ToGitHub\token.dat` file delete karo. Agli baar naya token poochhega.

## Command line se chalana (optional)

```powershell
# Pehle sirf dekho kya upload hoga (kuch upload nahi hoga, token bhi nahi chahiye)
powershell -ExecutionPolicy Bypass -File .\Upload-ToGitHub.ps1 `
  -LocalFolder "D:\PDFs" -TargetFolder "pdfs/class10" -DryRun

# Actual upload (repo ke saath)
powershell -ExecutionPolicy Bypass -File .\Upload-ToGitHub.ps1 `
  -LocalFolder "D:\PDFs" -Repo "myname/myrepo" -TargetFolder "pdfs/class10"

# Sirf PDF files upload karo (filter)
powershell -ExecutionPolicy Bypass -File .\Upload-ToGitHub.ps1 `
  -LocalFolder "D:\PDFs" -Repo "myname/myrepo" -TargetFolder "pdfs/class10" -Extensions ".pdf"

# Dusri branch me, apne commit message ke saath
powershell -ExecutionPolicy Bypass -File .\Upload-ToGitHub.ps1 `
  -LocalFolder "D:\PDFs" -Repo "myname/myrepo" -TargetFolder "pdfs" -Branch "dev" -Message "Add class 10 PDFs"

# Token param se ya environment variable se (prompt se bachne ke liye)
$env:GITHUB_TOKEN = "github_pat_..."
.\Upload-ToGitHub.ps1 -LocalFolder "D:\PDFs" -Repo "myname/myrepo" -TargetFolder "pdfs"
```

Saare parameters:

| Parameter | Matlab |
|---|---|
| `-LocalFolder` | Local folder path (na do to folder picker khulega) |
| `-Repo` | `owner/repo` ya GitHub URL |
| `-TargetFolder` | Repo ke andar folder (khaali = root) |
| `-Branch` | Branch name (default: repo ka default branch) |
| `-Message` | Commit message (default: `Upload N file(s) from '<folder>'`) |
| `-Token` | GitHub token (default: `GITHUB_TOKEN` env var, warna hidden prompt) |
| `-Extensions` | Filter, e.g. `.pdf` ya `.pdf,.png` (default: saari files) |
| `-DryRun` | Sirf list dikhao, upload mat karo |
| `-ResetToken` | Saved token delete karo, agla run naya token maangega |
| `-UseApi` | git ki jagah GitHub API method force karo |

## Limits aur dhyan rakhne wali baatein

- **Per file limit: 100 MB** (GitHub hard limit). 50 MB se upar warning aati hai par upload hota hai.
- **100 MB se badi file** is script se nahi jayegi (na hi normal git push se). Uske liye Git LFS ya file split karo.
- GitHub recommend karta hai repo **1 GB se chhota** rakho (hard limit 5 GB). Aapka ~100 MB bilkul fine hai.
- Ek folder me bahut saari badi files ho to script sab ek hi commit me daalti hai - 100-500 MB tak theek chalta hai.
- Ye script **delete nahi karti**: local folder se file delete karne pe repo se delete nahi hogi.
- Private repo ke liye bhi wahi steps, token us repo ke liye access rakhta hai.

## Troubleshooting

| Error | Matlab / Solution |
|---|---|
| `HTTP 401: Bad credentials` | Token galat/expired/copy adhura hua. Script saved token khud hata deti hai - `A` dabao aur naya token paste karo. |
| `HTTP 403: Resource not accessible by personal access token` (upload/blob step pe) | Token me likhne ki permission nahi. Classic token banao (`https://github.com/settings/tokens/new` -> **`repo`** tick -> Generate) aur `Upload-ToGitHub.bat -ResetToken` se naya token do. |
| `HTTP 404: Not Found` (repo step pe) | Repo ka naam galat hai ya token ko us repo ka access nahi hai. Fine-grained token me repo select kiya tha? |
| `HTTP 409` / repo khaali | Script khud handle kar leti hai: khaali repo me pehla commit bana degi. |
| `Branch 'xyz' nahi mila` | Error me repo ki available branches list dikhengi; `-Branch` ke saath sahi branch do. |
| `HTTP 422` / protected branch | Branch protected hai (direct push allowed nahi). Branch protection hatao ya `-Branch` se dusri branch do / PR banao. |
| `HTTP 400` + HTML `Whoa there! You have sent an invalid request` | GitHub ka API abuse/rate-limit block (bahut rapid large API requests pe aata hai). Ab script default me git push use karti hai isliye ye nahi aata. Agar `-UseApi` pe aaye to 1-2 minute ruk ke dobara try karo (script khud bhi retry karti hai). |
| `Could not resolve host: github.com` / `Network problem` | Internet ya DNS problem (Wi-Fi/hotspot disconnect, DNS fail). Script khud 3 baar retry karti hai; phir bhi fail ho to internet check karke `A` dabao. |
| `Sab kuch already up to date hai` | Files pehle se repo me same content ke saath hain. Kuch upload karne ki zaroorat nahi thi. |
| Push pe progress dheema dikh raha hai (`Writing objects: 40% ... 80 KiB/s`) | Normal hai - aapke internet ki upload speed pe depend karta hai. 96 MB push me 10-25 minute lag sakte hain. Window band mat karo, bas wait karo. |
| Folder picker nahi khula | Script aapse path text me pooch legi - full path paste kar do. |

## Alternative (agar aapko git aata hai)

Is PC pe `git` already installed hai. Ye bhi 25 MB browser limit bypass karta hai (per file 100 MB tak):

```powershell
git clone https://github.com/owner/repo.git
cd repo
# apne PDFs is folder me copy karo (target folder ke andar)
git add .
git commit -m "Add PDFs"
git push
```

Agar `git push` pe password maange to GitHub password nahi chalega - Personal Access Token hi daalna hoga (ya GitHub Desktop use karo).
Lekin upar wali `Upload-ToGitHub.bat` me clone/copy/push kuch nahi karna padta - folder select karo aur ho gaya.
