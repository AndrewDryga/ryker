use std::collections::HashMap;
use std::sync::Mutex;
use std::sync::Arc;

#[derive(Default)]
pub struct Batches(Mutex<HashMap<String, Arc<Mutex<Vec<u8>>>>>);

impl Batches {
    pub fn append(&self, name: &str, encode: impl FnOnce(&mut Vec<u8>)) {
        let batch = self.0.lock().unwrap().entry(name.to_owned()).or_default().clone();
        let mut bytes = batch.lock().unwrap();
        encode(&mut bytes);
    }
}
