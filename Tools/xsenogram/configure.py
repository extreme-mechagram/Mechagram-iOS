from pathlib import Path
import re,json,subprocess
p=Path('submodules/TelegramCore/Sources/Network/Network.swift')
s=p.read_text()
assert s.count('177.3.213.27')==1
s=s.replace('177.3.213.27','31.77.129.33')
old='MTDatacenterAddress(ip: $0, port: 443,'
assert s.count(old)==1
p.write_text(s.replace(old,'MTDatacenterAddress(ip: $0, port: 2398,'))
p=Path('submodules/MtProtoKit/Sources/MTDatacenterAuthMessageService.m')
s=p.read_text()
pem=Path('Tools/xsenogram/server-rsa-pkcs1.pub').read_text()
assert pem.startswith('-----BEGIN RSA PUBLIC KEY-----')
s,n=re.subn(r'@"-----BEGIN RSA PUBLIC KEY-----.*?-----END RSA PUBLIC KEY-----"',lambda _: '@'+json.dumps(pem),s,flags=re.S)
assert n==2,n
p.write_text(s)
p=Path('Telegram/BUILD')
p.write_text(p.read_text().replace('<string>Telegram</string>','<string>Xsenogram</string>'))
changed=subprocess.check_output(['git','diff','--name-only']).decode().splitlines()
assert set(changed)=={'submodules/TelegramCore/Sources/Network/Network.swift','submodules/MtProtoKit/Sources/MTDatacenterAuthMessageService.m','Telegram/BUILD'},changed
assert Path('submodules/TelegramUI/Components/Wallet/WalletCardComponent/Sources/WalletCardComponent.swift').is_file()
print('Latest upstream wallet/card and client features retained. Endpoint, RSA and display name configured.')
