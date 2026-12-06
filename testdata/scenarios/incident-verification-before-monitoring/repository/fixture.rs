use std::collections::HashMap;
use std::sync::Mutex;

#[derive(Default)]
pub struct Batches(Mutex<HashMap<String, Vec<u8>>>);

impl Batches {
    pub fn append(&self, name: &str, encode: impl FnOnce(&mut Vec<u8>)) {
        let mut batches = self.0.lock().unwrap();
        encode(batches.entry(name.to_owned()).or_default());
    }
}
