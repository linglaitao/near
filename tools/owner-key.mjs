// Only the public recipient is checked in. Keep credentials off argv and stderr.
import { constants, generateKeyPairSync, privateDecrypt, publicEncrypt } from 'node:crypto';
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';

const folder = join(homedir(), '.near');
const secret = join(folder, 'owner-ipa-private.pem');
const recipient = new URL('./owner-ipa-public.pem', import.meta.url);
const [, , action, commit] = process.argv;

if (action === 'init') {
  const { publicKey, privateKey } = generateKeyPairSync('rsa', {
    modulusLength: 3072,
    publicKeyEncoding: { type: 'spki', format: 'pem' },
    privateKeyEncoding: { type: 'pkcs8', format: 'pem' },
  });
  mkdirSync(folder, { recursive: true, mode: 0o700 });
  writeFileSync(secret, privateKey, { flag: 'wx', mode: 0o600 });
  writeFileSync(recipient, publicKey, { flag: 'wx' });
} else {
  try {
    if (!['seal', 'open'].includes(action) || !/^[a-f0-9]{7}$/.test(commit)) throw Error();
    const options = {
      key: readFileSync(action === 'seal' ? recipient : secret),
      padding: constants.RSA_PKCS1_OAEP_PADDING,
      oaepHash: 'sha256',
      oaepLabel: Buffer.from('Near/DSKey/v1/' + commit),
    };
    const data = readFileSync(0);
    process.stdout.write(action === 'seal' ? publicEncrypt(options, data) : privateDecrypt(options, data));
  } catch {
    console.error('Near owner key operation failed. Check the distribution key and build commit.');
    process.exitCode = 1;
  }
}
