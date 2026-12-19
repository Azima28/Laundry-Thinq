pub mod app {
    pub mod utils {
        pub fn contains_dryer_keyword(name: &str) -> bool {
            let low = name.to_ascii_lowercase();
            low.contains("pengering")
                || low.contains("kering")
                || low.contains("dryer")
                || low.contains("dry")
        }
    }
}

pub mod backend;
