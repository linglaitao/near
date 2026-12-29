//! Short, read-only AX subscription for phoneInfo. Never cache the tree or forward its text.
use super::reach::Link;
use idevice::{
    dvt::message::{Aux, AuxHeader, AuxValue, Message, MessageHeader, PayloadHeader},
    ReadWrite,
};
use plist::Value;
use std::{io::Cursor, time::Duration};
use tokio::{io::AsyncWriteExt, time::timeout};

const SERVICE: &str = "com.apple.accessibility.axAuditDaemon.remoteAXService";

fn invocation(id: u32, selector: &str, argument: Value, reply: bool) -> Vec<u8> {
    let arguments = Aux {
        header: AuxHeader::default(),
        values: vec![AuxValue::archived_value(argument)],
    };
    Message::new(
        MessageHeader::new(0, 1, id, 0, 0, reply),
        PayloadHeader::method_invocation(),
        Some(arguments),
        Some(selector.into()),
    ).serialize()
}

// Keyed archives can refer back to themselves. Resolve bounded UID chains, without
// instantiating any archived class or following child trees.
struct Archive(Value);

impl Archive {
    fn parse(data: &[u8]) -> Option<Self> {
        if data.len() > 8 * 1024 * 1024 { return None; }
        Some(Self(Value::from_reader(Cursor::new(data)).ok()?))
    }

    fn resolve<'a>(&'a self, mut v: &'a Value) -> Option<&'a Value> {
        for _ in 0..12 {
            let Some(uid) = v.as_uid() else { return Some(v) };
            v = self.0.as_dictionary()?.get("$objects")?.as_array()?.get(uid.get() as usize)?;
        }
        None
    }

    fn root(&self) -> Option<&Value> {
        self.resolve(self.0.as_dictionary()?.get("$top")?.as_dictionary()?.get("root")?)
    }

    fn field<'a>(&'a self, obj: &'a Value, key: &str) -> Option<&'a Value> {
        let dict = self.resolve(obj)?.as_dictionary()?;
        if let Some(value) = dict.get(key) { return self.resolve(value); }
        let keys = self.resolve(dict.get("NS.keys")?)?.as_array()?;
        let values = self.resolve(dict.get("NS.objects")?)?.as_array()?;
        let index = keys.iter().position(|k| self.resolve(k).and_then(Value::as_string) == Some(key))?;
        self.resolve(values.get(index)?)
    }

    fn orientation(&self) -> Option<u8> {
        let root = self.root()?;
        if self.field(root, "associatedRequestType")?.as_unsigned_integer()? != 11 { return None; }
        let dump = self.field(self.field(root, "resultData")?, "treeDump")?;
        let items = dump.as_array().or_else(|| self.field(dump, "NS.objects")?.as_array())?;
        items.iter().take(8192).find_map(|item| {
            if self.field(item, "associatedRequestType")?.as_unsigned_integer()? != 2
                || self.field(item, "attribute")?.as_unsigned_integer()? != 129 { return None; }
            let value = self.field(item, "resultData")?.as_unsigned_integer()?;
            (1..=4).contains(&value).then_some(value as u8)
        })
    }
}

fn orientation(bytes: &[u8]) -> Option<u8> {
    let wrapper = Archive::parse(bytes)?;
    let root = wrapper.root()?;
    let inner = root.as_data().or_else(|| wrapper.field(root, "NS.data")?.as_data())?;
    Archive::parse(inner)?.orientation()
}

async fn read(socket: &mut impl ReadWrite) -> Option<u8> {
    let mut options = plist::Dictionary::new();
    options.insert("com.apple.private.DTXBlockCompression".into(), 0.into());
    options.insert("com.apple.private.DTXConnection".into(), 1.into());
    socket.write_all(&invocation(1, "_notifyOfPublishedCapabilities:", options.into(), false)).await.ok()?;
    socket.write_all(&invocation(2, "clientNeedsAccessibility:", true.into(), true)).await.ok()?;
    for _ in 0..32 {
        let message = Message::from_reader(socket).await.ok()?;
        let header = message.message_header.serialize();
        let word = |at| Some(u32::from_le_bytes(header.get(at..at+4)?.try_into().ok()?));
        if word(28)? != 0 {
            let ack = MessageHeader::new(0, 1, word(16)?, word(20)?.checked_add(1)?,
                                        message.message_header.channel.checked_neg()?, false);
            socket.write_all(&Message::new(ack, PayloadHeader::default(), None, None).serialize()).await.ok()?;
        }
        if let Some(AuxValue::Array(data)) = message.aux.and_then(|a| a.values.into_iter().next()) {
            if let Some(direction) = orientation(&data) { return Some(direction); }
        }
    }
    None
}

impl Link {
    pub async fn accessibility_orientation(&mut self) -> Option<u8> {
        let port = self.services.services.get(SERVICE)?.port;
        let mut socket = timeout(Duration::from_millis(500), self.handle.connect(port)).await.ok()?.ok()?;
        let result = timeout(Duration::from_millis(1500), read(&mut socket)).await;
        let _ = timeout(Duration::from_millis(200), async {
            let _ = socket.write_all(&invocation(3, "clientNeedsAccessibility:", false.into(), true)).await;
            let _ = socket.shutdown().await;
        }).await;
        result.ok().flatten()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use plist::{Dictionary, Uid};

    fn obj(kv: &[(&str, Value)]) -> Value {
        Value::Dictionary(kv.iter().map(|(k, v)| (k.to_string(), v.clone())).collect::<Dictionary>())
    }

    fn archive(root: Value) -> Vec<u8> {
        let file = obj(&[("$objects", Value::Array(vec![root])),
                         ("$top", obj(&[("root", Value::Uid(Uid::new(0)))]))]);
        let mut bytes = Vec::new();
        file.to_writer_binary(&mut bytes).unwrap();
        bytes
    }

    #[test]
    fn reads_only_orientation_from_tree_update() {
        for (key, number, expected) in [(129, 3, Some(3)), (129, 9, None), (3, 1, None)] {
            let item = obj(&[("associatedRequestType", 2.into()), ("attribute", key.into()), ("resultData", number.into())]);
            let dump = obj(&[("treeDump", Value::Array(vec![item]))]);
            let tree = obj(&[("associatedRequestType", 11.into()), ("resultData", dump)]);
            assert_eq!(orientation(&archive(Value::Data(archive(tree)))), expected);
        }
        assert_eq!(orientation(&archive(Value::Uid(Uid::new(0)))), None);
        assert_eq!(orientation(b"broken"), None);
    }
}
