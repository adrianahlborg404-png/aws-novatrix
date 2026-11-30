# AWS-miljö från kod – Novatrix webbplats i AWS

[![CI](https://github.com/adrianahlborg404-png/aws-novatrix/actions/workflows/ci.yml/badge.svg)](https://github.com/adrianahlborg404-png/aws-novatrix/actions/workflows/ci.yml)

Kursprojekt där företaget **Novatrix AB** flyttar sin webbplats till AWS. En mapp per vecka, och varje vecka bygger vidare på samma miljö. Allt skapas och rivs med skript från repot, utan klick i konsolen.

> Projekt inom utbildningen Moln- och virtualiseringsspecialist, Campus Mölndal.

**Teknik:** AWS EC2 · AWS IAM · STS · S3 (livscykelregler) · VPC · subnät och route tables · internet gateway · NACL · Security groups · bastion host · VPC Flow Logs · CloudWatch Logs · RDS (MariaDB) · EFS · Secrets Manager · Application Load Balancer · Auto Scaling · SSM Run Command och State Manager · CloudWatch (agent, larm, dashboard, Logs Insights) · SNS · Lambda · EventBridge · CloudFormation (exports/imports, change sets, drift detection) · AWS CLI · CloudShell · SSM Parameter Store · user data (cloud-init) · Amazon Linux 2023 · Apache · PHP · WordPress · AWS Budgets · Bash · Git · GitHub Actions · ShellCheck · cfn-lint

| Vecka | Tema | Mapp |
|---|---|---|
| v42 | Compute – EC2-webbserver som skapas helt från kod | [v42](./v42) |
| v43 | IAM – användare, grupper, policies och roller enligt least privilege | [v43](./v43) |
| v44 | Nätverk och säkerhet – eget VPC, publika/privata subnät, NACL:er, security groups och bastion (defense in depth) | [v44](./v44) |
| v45 | Lagring och databas – WordPress mot RDS och EFS, backup till S3 med livscykelregel | [v45](./v45) |
| v46 | IaC med CloudFormation – hela stacken som kod i tre lager, parametriserad, med CI i GitHub Actions | [v46](./v46) |
| v47 | Skalbarhet och tillgänglighet – Application Load Balancer och Auto Scaling över två zoner, som kod | [v47](./v47) |
| v48 | Monitorering och cloud native – CloudWatch-agent, central loggning, larm, dashboard och Lambda-canary, som kod | [v48](./v48) |

Allt körs i **AWS CloudShell** i region **Stockholm (`eu-north-1`)**. Miljön rivs med `teardown.sh` efter varje arbetspass, och en budget i AWS Budgets (5 USD/mån) larmar innan något kostar.

---

## v42 – EC2-webbserver från kod

En EC2-instans med Apache visar Novatrix webbsida. Hela miljön skapas med ett kommando och rivs med ett annat.

```mermaid
flowchart LR
    A[GitHub-repo<br/>aws-novatrix] -->|git clone| B[AWS CloudShell<br/>bash deploy.sh]
    B -->|AWS CLI| C[EC2 t3.micro<br/>user-data.sh]
    C -.->|hämtar index.html| A
    D[Webbläsare] -->|http, port 80| C
```

**Byggt**
- EC2 `t3.micro` med senaste Amazon Linux 2023. AMI-ID:t hämtas från SSM Parameter Store, inte hårdkodat.
- User data installerar Apache och hämtar `index.html` från repot.
- Security group `novatrix-web-sg`: port 80 från alla, port 22 bara från min IP.
- Key pair `novatrix-key` (ED25519). `.gitignore` stoppar `*.pem` från repot.

**Kör**
```bash
cd aws-novatrix/v42/scripts
bash deploy.sh <DIN-PUBLIKA-IP>   # skapar allt, skriver ut publik IP
curl -I http://<PUBLIK-IP>        # HTTP/1.1 200 OK, Server: Apache
bash teardown.sh                  # tar bort allt
```

**Filer:** [`deploy.sh`](v42/scripts/deploy.sh) · [`user-data.sh`](v42/scripts/user-data.sh) · [`teardown.sh`](v42/scripts/teardown.sh) · [`index.html`](v42/webb/index.html)

---

## v43 – IAM och identitet

Webbsidan flyttas till en **privat S3-bucket** och allt som når den gör det via IAM med least privilege: människor via grupper, tjänster via roller. Inga åtkomstnycklar finns på servern eller i repot.

```mermaid
flowchart LR
    E[erik-utv<br/>grupp novatrix-utveckling] -->|sts:AssumeRole<br/>kräver tagg team=utveckling| D[novatrix-deploy-role]
    D -->|s3:PutObject<br/>bara webb/*| S[(S3 novatrix-webb-KONTO<br/>privat)]
    W[novatrix-web-role<br/>på EC2-instansen] -->|s3:GetObject<br/>bara webb/*| S
    W --> A[Apache visar index.html<br/>synkas varje minut]
    AN[anna-drift<br/>grupp novatrix-drift] -->|start/stopp/omstart<br/>bara tagg Projekt=novatrix| I[EC2 novatrix-web-v43]
    I --- W
```

**Byggt**

| Identitet | Får göra |
|---|---|
| `anna-drift` (grupp `novatrix-drift`) | Se, starta, stoppa och starta om instanser med tagg `Projekt=novatrix` i Stockholm. Inte terminera, inte S3. |
| `erik-utv` (grupp `novatrix-utveckling`) | Bara anta `novatrix-deploy-role` |
| `novatrix-deploy-role` | Läsa och skriva `webb/*` i bucketen. Kräver tagg `team=utveckling`, max 1 h session. |
| `novatrix-web-role` (på EC2) | Bara läsa `webb/*`. IMDSv2 krävs. |

- Användarna har varken lösenord eller nycklar. Behörigheter sitter på grupper, aldrig på personer.
- Egna policies som JSON-mallar i [`v43/policies/`](v43/policies) i stället för AWS-hanterade (som ger åtkomst till *alla* buckets).
- En systemd-timer på servern hämtar `index.html` från S3 varje minut.

**Kör**
```bash
cd aws-novatrix/v43/scripts
bash iam-setup.sh                 # bucket, policies, grupper, användare, roller
bash deploy.sh <DIN-PUBLIKA-IP>   # EC2 med novatrix-web-role
bash verify.sh                    # testar varje identitet, tillåtet och nekat
bash visa-iam.sh                  # skriver ut allt som är uppsatt
bash teardown.sh
```

**Resultat:** `verify.sh` gav **16 OK, 0 FEL**. Kedjan erik-utv → deploy-roll → S3 → EC2-roll → webbsida fungerar, och varje identitet nekas allt utanför sin roll.

**Problem:** första körningen gav 15 OK, 1 FEL. En ny access key godkändes av STS men inte direkt av EC2, eftersom IAM är *eventually consistent*. `verify.sh` väntar nu tills EC2 känner igen nyckeln (`AuthFailure` betyder okänd identitet, `UnauthorizedOperation` betyder nekad av policy).

**Filer:** [`iam-setup.sh`](v43/scripts/iam-setup.sh) · [`deploy.sh`](v43/scripts/deploy.sh) · [`user-data.sh`](v43/scripts/user-data.sh) · [`verify.sh`](v43/scripts/verify.sh) · [`visa-iam.sh`](v43/scripts/visa-iam.sh) · [`teardown.sh`](v43/scripts/teardown.sh) · [`policies/`](v43/policies)

---

## v44 – Nätverk och säkerhet (VPC, defense in depth)

Webbservern flyttar till ett **eget VPC** med publika och privata subnät. Trafiken filtreras i flera lager och bara det nödvändiga släpps igenom: webben på HTTP/HTTPS, SSH bara via en bastion från min IP, allt annat stängt. Nätverket är definierat som kod i CloudFormation. IAM och S3 från v43 återanvänds.

![Nätverksskiss v44](v44/docs/natverk.png)

**Byggt**

| Subnät | CIDR | Typ | Innehåll |
|---|---|---|---|
| `novatrix-public-web` | `10.0.1.0/24` | Publikt | Webbserver (Apache HTTP/HTTPS) |
| `novatrix-public-mgmt` | `10.0.2.0/24` | Publikt | Bastion, enda vägen in för SSH |
| `novatrix-private-db-a/b` | `10.0.11.0/24`, `10.0.12.0/24` | Privat | Förberett för databasen i v45 (två AZ) |

| Lager | Skydd |
|---|---|
| Routing | Bara publika subnät har route till internet gateway. De privata har ingen väg ut. |
| NACL per subnät | Stateless. Bara nödvändiga portar plus svarstrafik, allt annat DENY. |
| Security groups | Kedjan admin-IP → bastion → webb → databas. Ingen fri utgående trafik. |
| Bastion | Ingen IAM-roll, ingen väg ut. Webbservern exponerar aldrig port 22. |
| VPC Flow Logs | ACCEPT och REJECT loggas till CloudWatch. |

**Kör**
```bash
cd aws-novatrix/v43/scripts && bash iam-setup.sh
cd ../../v44/scripts
bash deploy.sh <DIN-PUBLIKA-IP>   # CloudFormation-stacken + webbserver + bastion
bash verify.sh                    # tillåten och blockerad trafik, ett lager i taget
bash visa-trafik.sh 60            # sammanfattning av flow logs
bash teardown.sh                  # allt, även IAM och S3 från v43
```

SSH från datorn sker via bastion med `ProxyJump`. `deploy.sh` skriver ut ett färdigt block till `~/.ssh/config`, och sedan räcker `ssh novatrix-web`.

**Resultat:** `verify.sh` gav **21 OK, 0 FEL**. Testet där ett lager öppnas i taget visar att NACL stoppar när security groupen är öppen, och tvärtom. Flow logs visade automatiska skanningar från internet mot SSH, RDP, MS SQL, MongoDB och Redis, som alla blockerades.

**Filer:** [`natverk.yaml`](v44/cloudformation/natverk.yaml) · [`deploy.sh`](v44/scripts/deploy.sh) · [`user-data.sh`](v44/scripts/user-data.sh) · [`verify.sh`](v44/scripts/verify.sh) · [`visa-trafik.sh`](v44/scripts/visa-trafik.sh) · [`teardown.sh`](v44/scripts/teardown.sh) · [`natverk.svg`](v44/docs/natverk.svg)

---

## v45 – Lagring och databas (WordPress)

WordPress-stacken tar form: en hanterad databas, delad lagring för WordPress-filerna och objektlagring för backup. Databasen ligger i de privata subnäten från v44 och nås bara från webbservern. Datalagret är kod i CloudFormation ([`data.yaml`](v45/cloudformation/data.yaml)) och läggs som en egen stack ovanpå nätverksstacken från v44. Rollen från v43 återanvänds.

![Arkitektur v45](v45/docs/arkitektur.png)

**Byggt och valda nivåer**

| Komponent | Val | Varför |
|---|---|---|
| RDS MariaDB 11.4 | `db.t3.micro`, 20 GB `gp3`, en AZ | Minsta klassen räcker för en liten sajt och ryms i Free plan. `gp3` ger 3 000 IOPS i grunden till samma pris som `gp2`. Multi-AZ dubblar kostnaden och väljs i drift när sajten inte får ligga nere. 11.4 i stället för 11.8, som kräver TLS för alla anslutningar. |
| RDS automatisk backup | 1 dag (max på Free plan) | I drift hade jag valt **7 dagar**: ett fel som görs på fredagen och upptäcks på måndagen går fortfarande att återställa, med point-in-time restore till valfri minut. Backuputrymme upp till databasens storlek ingår utan extra kostnad. |
| EFS | Regional, `bursting`, krypterad, IA efter 30 dagar | Filerna överlever att webbservern byts ut, och flera webbservrar kan dela dem. `bursting` har ingen avgift per läst GB. Filer som inte används flyttas till billigare Infrequent Access. One Zone hade varit ungefär hälften så dyrt, men faller om AZ:n faller. |
| S3 `novatrix-backup-<konto>` | Privat, AES256, bara HTTPS, livscykelregel | En `mysqldump` varje natt kl 02:00. Regeln raderar filer under `backup/` efter **14 dagar**, så lagringen växer inte för evigt. |
| Lösenord | Secrets Manager | Genereras när stacken skapas. Finns aldrig i repot, skripten eller loggarna. `wp-config.php` skrivs av user data, så WordPress-installationen frågar inte efter något lösenord. |

**Säker åtkomst i lager**

| Lager | Skydd |
|---|---|
| Routing | De privata subnäten har ingen väg till internet. |
| NACL | De privata subnäten släpper bara in 3306 och 2049, och bara från webbsubnätet. |
| Security groups | `db-sg` och `efs-sg` släpper bara in `web-sg`, och har ingen utgående trafik. Webbservern får bara 443 ut, plus 3306 och 2049 till just de grupperna. |
| Ingen publik adress | `PubliclyAccessible: false`, DNS-namnet pekar på en privat IP. |
| Kryptering | RDS, EFS och S3 i vila. EFS även på vägen (`tls`). S3 nekar allt utan HTTPS. |
| IAM | Rollen får bara läsa *den här* hemligheten och bara skriva nya filer under `backup/`. |

**Kör**
```bash
cd aws-novatrix/v43/scripts && bash iam-setup.sh
cd ../../v45/scripts
bash deploy.sh <DIN-PUBLIKA-IP>   # nätverk (v44) + datastack + WordPress-server + bastion
# öppna http://<webb-ip> och kör WordPress-installationen (språk, namn, admin-konto)
bash verify.sh                    # WordPress, databas, EFS, S3, åtkomst och en backup
bash teardown.sh                  # allt, även nätverket och IAM
```

**Resultat:** `verify.sh` gav **27 OK, 0 FEL**. WordPress är installerat mot RDS (12 tabeller) med uppladdade filer på EFS, databasen och EFS nås bara från webbservern, och en databasdump hamnade i `backup/` i S3.

**Filer:** [`data.yaml`](v45/cloudformation/data.yaml) · [`deploy.sh`](v45/scripts/deploy.sh) · [`user-data.sh`](v45/scripts/user-data.sh) · [`verify.sh`](v45/scripts/verify.sh) · [`teardown.sh`](v45/scripts/teardown.sh) · [`arkitektur.svg`](v45/docs/arkitektur.svg)

---

## v46 – IaC med CloudFormation (hela stacken som kod)

Hela miljön från v42–v45 är nu kod: nätverk, säkerhet, IAM-roll, databas, lagring och servrar. Tre stackar byggs med ett kommando och rivs med ett annat, utan ett enda steg i konsolen och utan något kvar från tidigare veckor. Strukturen följer kursens startpaket (tre lager, `Prefix`, samma exportnamn), fylld med mitt eget nät från v44.

![IaC-flöde v46](v46/docs/iac.png)

**De tre lagren**

| Stack | Mall | Innehåll |
|---|---|---|
| `novatrix-natverk` | [`natverk.yaml`](v46/cloudformation/natverk.yaml) | VPC, 2 publika och 2 privata subnät (adresserna räknas ut från `VpcCidr` med `!Cidr`), routing, en NACL per subnät, security groups för bastion, webb, databas och EFS, VPC Flow Logs |
| `novatrix-data` | [`data.yaml`](v46/cloudformation/data.yaml) | Subnet group, lösenord i Secrets Manager, RDS MariaDB, EFS med mount targets i båda AZ, S3-bucket för backup med livscykelregel |
| `novatrix-webb` | [`webb.yaml`](v46/cloudformation/webb.yaml) | Webbserverns roll, key pair, launch templates med IMDSv2, WordPress-servern och bastion |

Lagren hänger ihop med **exports och `!ImportValue`**, så det finns inga ID:n att klistra in. Det styr också ordningen: en stack vars exports används går inte att radera, så rivningen sker i omvänd ordning (webb → data → nätverk).

**Från skript till kod**

| Tidigare | I v46 |
|---|---|
| v43: `iam-setup.sh` skapar rollen med CLI | `AWS::IAM::Role` i `webb.yaml` |
| v42–v45: key pair och EC2 med `aws ec2 run-instances` | `AWS::EC2::KeyPair`, launch templates och `AWS::EC2::Instance`. Privata nyckeln sparas av AWS i SSM Parameter Store och hämtas av `deploy.sh` |
| v45: skriptet läser ID:n från v44 och skickar dem som parametrar | `!ImportValue`, inga ID:n i skripten |
| v45: datastacken lägger regler i v44:s security groups och NACL | Alla regler ligger i nätverksmallen, inget ändras utanför sin egen stack |
| Man ser inte om servern faktiskt blev klar | `CreationPolicy` + `cfn-signal`: webbstacken blir klar först när WordPress svarar och når databasen. Annars rullas den tillbaka. |

**Parametriserat och återanvändbart**

Det som skiljer en miljö från en annan står i en parameterfil, inte i mallarna. Allt får namn från `Prefix`, även exports, buckets och roller. Därför kan en andra, helt fristående kopia byggas i samma konto:

```bash
bash deploy.sh -p ../parametrar/novatrix-test.env <DIN-PUBLIKA-IP>   # novatrix-test-*, VPC 10.1.0.0/16
bash teardown.sh -p ../parametrar/novatrix-test.env
```

| Parameterfil | Innehåll |
|---|---|
| [`novatrix.env`](v46/parametrar/novatrix.env) | Kursmiljön: `PREFIX=novatrix`, `VPC_CIDR=10.0.0.0/16`, instanstyp, RDS-klass, lagring och backupdagar |
| [`novatrix-test.env`](v46/parametrar/novatrix-test.env) | Samma kod, `PREFIX=novatrix-test` och `VPC_CIDR=10.1.0.0/16` |

**Varför mitt eget nät i stället för startpaketets**

Startpaketets `natverk.yaml` har ett publikt subnät där webbservern tar emot SSH direkt från min IP, en NACL och fri utgående trafik. Jag har behållit strukturen (stacknamn, `Prefix`, `MyIp` och exportnamnen som de andra lagren importerar), men fyllt den med nätet från v44. Uppgiften är att göra *min* stack till kod, och VG-kravet är säkerhet i flera lager:

- **Bastion i ett eget mgmt-subnät.** Webbservern exponerar aldrig port 22 mot internet.
- **En NACL per subnät** (webb, mgmt, privat) i stället för en.
- **Begränsad utgående trafik.** Webben får bara 443 ut, plus databasen och EFS. Databasen, EFS och bastion når inte internet alls.
- **VPC Flow Logs**, så att jag kan visa vad som släpps igenom och vad som blockeras.

Adresserna skiljer sig därför från skelettet: där är `10.0.2.0/24` ett privat subnät, hos mig är det mgmt-subnätet. De privata subnäten ligger kvar på `10.0.11.0/24` och `10.0.12.0/24` som i v44.

**Versionshantering som arbetsverktyg**

Alla ändringar går via Git. Ingenting ändras för hand i konsolen.

1. Ändra mallen, committa och pusha. **CI** i GitHub Actions kontrollerar skripten (`bash -n`, ShellCheck) och mallarna (cfn-lint) och ger en grön bock eller ett rött kryss.
2. `git pull` i CloudShell.
3. `bash andring.sh <lager>` skapar ett **change set** och visar vad som kommer att läggas till, ändras eller ersättas, *innan* något rörs.
4. `j` kör ändringen, `n` kastar change setet.
5. `verify.sh` kör **drift detection**, som visar om någon har ändrat något i konsolen som inte finns i koden.

**Kör (återskapa hela stacken från repot)**

Från ett tomt konto behövs bara CloudShell och repot. Ingenting från v42–v45 behöver finnas.

```bash
git clone https://github.com/adrianahlborg404-png/aws-novatrix.git
cd aws-novatrix/v46/scripts
bash deploy.sh <DIN-PUBLIKA-IP>   # validera, nätverk -> data -> webb, 15-25 min första gången
# öppna http://<webb-ip> och kör WordPress-installationen (språk, namn, admin-konto)
bash verify.sh                    # stackar, drift, WordPress, data, lagring och åtkomst
bash andring.sh webb              # en ändring visas som change set innan den körs
bash teardown.sh                  # webb -> data -> nätverk
```

`deploy.sh` är samma kommando för att skapa och för att uppdatera: CloudFormation räknar ut skillnaden. Kursens två demomallar från startpaketet ligger i [`v46/demo`](v46/demo).

**Resultat:** hela stacken byggdes från ett tomt konto med `deploy.sh` på cirka 15 minuter. `verify.sh` gav **35 OK, 1 FEL**. Felet var drift på key pairen: CloudFormation förväntar sig stackens taggar (`Projekt`, `Miljo`) men sätter dem inte på key pairs. Ingen ändring hade gjorts utanför koden, och taggarna står nu direkt i mallen. Ändringen för Delmoment 4 (CPU-larmet `WebCpuAlarm`) infördes via commit, CI och change set.

**Filer:** [`natverk.yaml`](v46/cloudformation/natverk.yaml) · [`data.yaml`](v46/cloudformation/data.yaml) · [`webb.yaml`](v46/cloudformation/webb.yaml) · [`parametrar/`](v46/parametrar) · [`deploy.sh`](v46/scripts/deploy.sh) · [`verify.sh`](v46/scripts/verify.sh) · [`andring.sh`](v46/scripts/andring.sh) · [`teardown.sh`](v46/scripts/teardown.sh) · [`ci.yml`](.github/workflows/ci.yml) · [`iac.svg`](v46/docs/iac.svg)

---

## v47 – Skalbarhet och tillgänglighet (ALB och Auto Scaling)

WordPress körs nu på en **grupp** servrar i stället för en. En Application Load Balancer tar emot all trafik och skickar den bara till servrar som klarar dess health check. En Auto Scaling-grupp håller 2–4 servrar igång över två zoner, skalar efter CPU och byter ut servrar som slutar svara. Allt är kod, byggt på v46-mallarna.

```mermaid
flowchart LR
    U[Besökare] -->|HTTP 80| ALB[Application Load Balancer<br/>zon a + zon b]
    ALB -->|health check /| A[WordPress<br/>zon a]
    ALB -->|health check /| B[WordPress<br/>zon b]
    ALB -.->|vid last| C[WordPress<br/>3:e och 4:e]
    subgraph ASG[Auto Scaling-grupp 2-4 servrar, mål 50 % CPU]
      A
      B
      C
    end
    A & B & C --> DB[(RDS)]
    A & B & C --> EFS[(EFS wp-content)]
```

**Byggt**

| Del | Lösning |
|---|---|
| Launch template | Beskriver en WordPress-server: AMI från SSM, IMDSv2, detaljerad övervakning (CPU varje minut), roll och user data. Varje ny server blir identisk. |
| Auto Scaling | Min 2 (en per zon), max 4. Target tracking håller snitt-CPU runt 50 %. Health check-typ ELB: en server som load balancern underkänner byts ut. |
| Load balancer | Internetvänd ALB i båda zonerna. Health check på `/` var 10:e sekund (200 eller 302 godkänns), 2 missar ger ingen trafik. |
| Nätverk | Nytt publikt webbsubnät i zon b (`10.0.3.0/24`). Webbservrarna tar bara emot HTTP från load balancerns security group, aldrig direkt från internet. |
| Utrullning | Rolling update: när mallen ändras byts servrarna ut en i taget, och varje ny server måste signalera (`cfn-signal`) att WordPress fungerar. |
| Flera servrar | Gemensamma WordPress-nycklar från Secrets Manager (annars blir inloggningen ogiltig mellan servrar). Backupen skriver dagens fil, så att flera servrar inte skapar dubletter. |
| Styrning | SSM Run Command i stället för SSH. `verify.sh`, `last.sh` och `fel.sh` når servrarna utan att öppna några portar. |

**Varför publika subnät och inte NAT gateway:** servrarna behöver nå internet för paket och WordPress. En NAT gateway kostar drygt 30 USD i månaden plus en avgift per GB trafik, och för hög tillgänglighet behövs en per zon, alltså två. Det hade gjort hela miljön nästan dubbelt så dyr (se kostnadsberäkningen nedan). Därför ligger servrarna i publika subnät, men security groupen släpper bara in trafik från load balancern. I produktion hade de legat i privata subnät bakom en NAT gateway, eller använt VPC endpoints. Då har de ingen publik adress alls, och ett misstag i en security group kan inte exponera dem.

**Kostnadsberäkning** ([AWS Pricing Calculator](https://calculator.aws/#/estimate?id=fd22111b4626babcad03f21ba25125fedd8f0418), Europe (Stockholm), On-Demand, gjord 2026-11-30)

Antaganden: allt står uppe hela månaden (730 timmar), liten trafik (cirka 1 anrop per sekund, några GB i månaden), ingen Free Tier-rabatt.

| Del | USD/mån |
|---|---:|
| 2 webbservrar `t3.micro`, 8 GB `gp3`, detaljerad övervakning | 21,31 |
| Publika IPv4, 5 st (2 webb, bastion, 2 för ALB) | 18,25 |
| Application Load Balancer | 17,70 |
| RDS MariaDB `db.t3.micro`, Single-AZ, 20 GB `gp3` | 14,81 |
| Bastion `t3.micro` | 8,55 |
| Secrets Manager, 2 hemligheter | 0,81 |
| EFS, 1 GB | 0,42 |
| S3 backup, 1 GB | 0,02 |
| **Normal last (2 webbservrar)** | **81,87** |
| Vid uppskalning: +2 webbservrar och +2 IPv4 | +28,61 |
| **Fullt uppskalat (4 webbservrar hela månaden)** | **110,48** |

Uppskalat är ett tak: gruppen skalar bara ut under topparna och tillbaka efteråt, så verklig kostnad hamnar mellan 82 och 110 USD. De största posterna är webbservrarna, de publika IPv4-adresserna och load balancern. Två NAT gateways för privata subnät hade lagt till drygt 60 USD plus trafik. Under kursen står miljön bara uppe några timmar åt gången, cirka 0,11 USD i timmen.

**Kör**
```bash
cd aws-novatrix/v47/scripts
bash deploy.sh <DIN-PUBLIKA-IP>   # nätverk -> data -> webb (ALB + ASG), 15-25 min
# öppna adressen som skrivs ut och installera WordPress
bash verify.sh                    # stackar, ALB, fördelning över servrar och zoner, ASG, servrarna inifrån
bash last.sh                      # CPU-last i 8 min, följer utskalningen
bash fel.sh                       # en server kraschar, sajten anropas varannan sekund under tiden
bash teardown.sh
```

**Svar på last och fel utan handpåläggning**
- **Last:** snitt-CPU över 50 % → CloudWatch-larmet från target tracking → desired höjs → nya servrar startar från launch templaten, installerar WordPress, monterar EFS, hämtar hemligheterna och läggs till bakom load balancern när health checken går igenom. När lasten är borta skalar gruppen ner en server i taget, och load balancern tömmer varje server på pågående anrop i 30 sekunder innan den stängs.
- **Fel:** en server som inte svarar på health checken får ingen trafik. Auto Scaling ersätter den i samma zon, så att gruppen förblir spridd över båda zonerna.
- **Ny version:** en ändring i launch templaten rullas ut med rolling update, en server i taget, och varje ny server måste signalera att WordPress fungerar innan nästa byts.

**Resultat:** första deployen misslyckades. Troligen kopierade två servrar som startade samtidigt WordPress till samma EFS och krockade, så en skickade FAILURE och webbstacken rullades tillbaka (loggarna försvann med servrarna). Det rättades med ett lås på EFS (`flock`). Efter det byggdes allt från repot. `verify.sh` gav **26 OK, 0 FEL** (20 anrop fördelades 9/11 över två servrar i två zoner). `last.sh`: CPU 100 % → gruppen gick från 2 till 4 servrar på 3 minuter och skalade ner till 2 igen efter cirka 25 minuter. `fel.sh`: en server terminerades hårt. Load balancern slutade använda den efter 33 s, ersättaren var frisk efter 153 s och 78 av 84 anrop lyckades. De 6 som misslyckades kom under de första 25 sekunderna, innan load balancern hade märkt felet.

**Filer:** [`natverk.yaml`](v47/cloudformation/natverk.yaml) · [`data.yaml`](v47/cloudformation/data.yaml) · [`webb.yaml`](v47/cloudformation/webb.yaml) · [`parametrar/`](v47/parametrar) · [`deploy.sh`](v47/scripts/deploy.sh) · [`verify.sh`](v47/scripts/verify.sh) · [`last.sh`](v47/scripts/last.sh) · [`fel.sh`](v47/scripts/fel.sh) · [`andring.sh`](v47/scripts/andring.sh) · [`teardown.sh`](v47/scripts/teardown.sh) · [`arkitektur.svg`](v47/docs/arkitektur.svg)

---

## v48 – Monitorering och cloud native

Den skalbara lösningen från v47 övervakas nu centralt: CPU, minne, disk och loggar från alla servrar, larm till e-post och en dashboard. Dessutom finns en serverless canary som testar sajten utifrån. Allt ligger i en egen stack, `novatrix-overvakning`, ovanpå v47 och läser v47:s exports.

```mermaid
flowchart LR
    subgraph ASG[Auto Scaling-grupp v47]
      W1[WordPress + CloudWatch-agent]
      W2[WordPress + CloudWatch-agent]
    end
    SSM[SSM State Manager<br/>installerar agenten] -.-> W1 & W2
    W1 & W2 -->|minne, disk| CW[CloudWatch Metrics]
    W1 & W2 -->|Apache, PHP, backup| L[CloudWatch Logs<br/>Logs Insights]
    ALB[Load balancer] --> CW
    RDS[(RDS)] --> CW
    EB[EventBridge var 5:e min] --> LA[Lambda canary] -->|HTTP| ALB
    LA -->|SiteUp, svarstid| CW
    CW --> AL[9 larm] --> SNS[SNS] --> M[E-post]
    CW --> D[Dashboard novatrix-drift]
```

**Byggt**

| Del | Lösning |
|---|---|
| Agent | CloudWatch-agenten installeras med en SSM State Manager-association som riktar sig mot Auto Scaling-gruppens tagg. Den hamnar på alla servrar, även de som startas senare. Konfigurationen ligger i SSM Parameter Store. |
| Mätvärden | CPU (EC2), minne och disk (agenten; EC2 mäter inte dessa själv), per server och för hela gruppen. Load balancern (trafik, 5xx, svarstid, friska servrar) och RDS (CPU, anslutningar, ledig lagring). |
| Loggar | Apache access och error, PHP, cloud-init och backup till CloudWatch Logs, en logström per server, 7 dagars lagring. Sparade Logs Insights-frågor: anrop per server, mest efterfrågade sidor, fel och backuper. |
| Larm | 9 larm till SNS och e-post: CPU, minne, disk, ohälsosam server, 5xx från load balancern, 5xx i Apache-loggarna (metric filter), databasens CPU och lagring, samt att sajten är nere enligt canaryn. |
| Dashboard | `novatrix-drift`: larmstatus, trafik, antal servrar, svarstid, CPU, minne och disk, databas, canary och anrop per server ur loggarna. |
| Cloud native | Lambda-funktion som EventBridge kör var 5:e minut. Den anropar sajten som en besökare och skickar `SiteUp` och svarstid till CloudWatch. |

**Kör** (efter v47)
```bash
cd aws-novatrix/v48/scripts
bash deploy.sh                    # bekräfta sedan prenumerationen i mejlet från AWS
bash verify.sh                    # agenten, loggar, larm, canary och dashboard
bash verify.sh --testlarm         # skickar ett testlarm till e-posten
bash loggar.sh                    # kör de sparade loggfrågorna
bash teardown.sh                  # övervakningen och hela v47
```

**Varför central monitorering behövs i en skalbar miljö**
- **Servrarna är tillfälliga.** Auto Scaling startar och tar bort servrar hela tiden. Loggar som bara ligger på servern försvinner när den termineras. Centralt finns de kvar i 7 dagar, även för en server som kraschade.
- **Helheten är det som räknas.** Med 2–4 servrar som byts ut går det inte att logga in på "servern" och titta. CPU, minne och disk måste ses för hela gruppen, och loggarna måste gå att söka i över alla servrar samtidigt (Logs Insights).
- **Skalningen bygger på mätvärden.** Target tracking styrs av CPU i CloudWatch. Utan mätvärden ingen automatisk skalning.
- **Minne och disk syns inte utifrån.** EC2 mäter CPU men inte minne eller disk. En full disk eller ett minnesläckage stoppar WordPress utan att CPU-grafen visar något. Därför behövs agenten.
- **Larm i stället för att titta.** Ingen sitter och tittar på grafer. Larm med tröskelvärden skickar mejl när något händer, och mejlet när larmet går tillbaka till OK visar att problemet är löst.
- **Utifrån-perspektivet.** Servrarna kan vara friska medan sajten ändå är nere för besökarna (DNS, load balancer, databas). Canaryn mäter det besökaren ser.

**Cloud native-strategi för Novatrix**

Steg 1 är gjort: drift-uppgifter körs serverless. Canaryn är en Lambda-funktion som EventBridge startar var 5:e minut. Den har ingen server att patcha och kostar bara när den körs. Nästa kandidat är backupen: RDS egna snapshots via AWS Backup i stället för `mysqldump` från en webbserver.

Steg 2 är att flytta **WordPress till containers på Amazon ECS med Fargate**. Jag väljer Fargate eftersom WordPress är en långlivad PHP-applikation med filer på disk. Den passar inte Lambda, och Novatrix är för litet för att driva ett eget Kubernetes-kluster (EKS).

| Del idag (v47) | Med ECS Fargate |
|---|---|
| Launch template med user data som installerar WordPress vid varje start | En container-image med WordPress, teman och plugins, byggd i GitHub Actions och lagrad i ECR |
| Auto Scaling-grupp med EC2 | ECS-tjänst med 2–4 tasks i två zoner, Service Auto Scaling på CPU eller anrop per target |
| ALB → instanser | Samma ALB → tasks (target type `ip`) |
| EFS monteras med fstab | EFS som volym i task-definitionen (stöds av Fargate) |
| Hemligheter hämtas i user data | `secrets` i task-definitionen hämtar från Secrets Manager |
| CloudWatch-agent installerad via SSM | Loggdrivern `awslogs` och Container Insights för CPU och minne per task |
| Bastion och SSM för felsökning | ECS Exec, ingen bastion |

- **Skalbarhet:** en task startar på sekunder i stället för cirka 3 minuter. WordPress är redan installerat i imagen, och inget operativsystem behöver starta. Storleken kan väljas finare (till exempel 0,25 vCPU och 0,5 GB).
- **Kostnad:** betalning per vCPU och GB per sekund. Vid jämn last kostar det ungefär som två `t3.micro`. Vinsten kommer när det går att skala ner utanför kontorstid och slippa bastion och överdimensionerade servrar. Tasks i privata subnät behöver NAT eller VPC endpoints för att hämta images och skicka loggar, och det måste räknas in.
- **Drift:** inga servrar att patcha och ingen agent att installera. Varje version är en image med en tagg. Utrullning sker med rolling deploy och circuit breaker som rullar tillbaka automatiskt, och återställning går till föregående tagg.

Databasen ligger kvar i RDS, som redan är en hanterad tjänst. Bilder och statiska filer kan senare flyttas till S3 med CloudFront framför.

**Resultat:** stacken med 31 resurser skapades från koden på cirka 3 minuter. Agenten installerades på alla fyra servrarna, som var igång efter belastningstestet. `verify.sh` gav **25 OK, 0 FEL**: agenten kör på varje server, minne och disk finns i CloudWatch, loggarna kommer fram med en loggström per server, alla 9 larmen är OK och prenumerationen är bekräftad. Canaryn svarade `{"uppe": 1, "status": 200, "ms": 148}`. `verify.sh --testlarm` gav ett ALARM-mejl inom en minut. Dashboarden visar CPU-toppen från `last.sh` och övergången från 2 till 4 servrar. `loggar.sh` hittade alla tre backuper, även en som gjordes innan agenten fanns, och inga fel i Apache eller PHP.

**Filer:** [`overvakning.yaml`](v48/cloudformation/overvakning.yaml) · [`parametrar/`](v48/parametrar) · [`deploy.sh`](v48/scripts/deploy.sh) · [`verify.sh`](v48/scripts/verify.sh) · [`loggar.sh`](v48/scripts/loggar.sh) · [`teardown.sh`](v48/scripts/teardown.sh) · [`overvakning.svg`](v48/docs/overvakning.svg)

---

## Vad jag lärde mig

| Vecka | Lärdomar |
|---|---|
| v42 | User data körs bara vid första start. Hårdkoda inte det som ändras, som AMI-ID. Skript ska tåla att köras igen. |
| v43 | En roll ger tillfälliga credentials, inte fasta nycklar. Att anta en roll kräver både identitetspolicy och trust policy. Least privilege handlar om resurser och villkor, inte bara actions. Testa nekat lika noga som tillåtet. |
| v44 | Publikt eller privat bestäms av routing. NACL (stateless, kan neka) och security groups (stateful, pekar på varandra) kompletterar varandra. Begränsa utgående trafik också. Internet skannar öppna portar inom minuter. |
| v45 | Hanterade tjänster (RDS, EFS) tar bort drift men kräver att man tänker på nätverk och åtkomst. Lösenord hör hemma i Secrets Manager, inte i filer. En backup som inte är testad är ingen backup. |
| v46 | Med IaC blir miljön reproducerbar. Change sets visar vad som händer innan det körs. "Klar" ska betyda fungerande (`cfn-signal`). Drift detection hittar ändringar som gjorts vid sidan av koden. |
| v47 | Fler servrar ger nya problem: delad lagring kräver lås, sessioner kräver samma nycklar. En hård krasch ger några sekunders fel innan health checken märker det, medan en planerad inskalning först tömmer servern på anrop. Kostnaden styrs mest av antalet servrar och publika IPv4-adresser. |
| v48 | Tillfälliga servrar kräver central loggning och övervakning. Minne och disk kräver en agent. Larm ska gå både vid fel och vid återhämtning. Canaryn mäter det besökaren ser. Containers på Fargate är nästa steg för WordPress, och serverless passar drift-uppgifter. |
