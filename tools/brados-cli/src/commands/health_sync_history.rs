use std::collections::HashSet;

use serde_json::{Map, Value};

use super::health_sync::with_query;
use crate::cli::{HealthHistoryPageOptions, MeasurementRecordType};
use crate::client::{extract_data, ApiClient};
use crate::error::CliError;
use crate::output::print_success;

const HISTORY_PATH: &str = "/health-sync/history/v1";

pub fn status(client: &ApiClient) -> Result<(), CliError> {
    let data: Value = extract_data(client.get(&format!("{HISTORY_PATH}/status"))?)?;
    print_success(&data);
    Ok(())
}

pub fn daily_movement(
    client: &ApiClient,
    page: HealthHistoryPageOptions,
    start: Option<String>,
    end: Option<String>,
) -> Result<(), CliError> {
    read_history(
        client,
        "daily-movement",
        vec![("start", start), ("end", end)],
        page,
    )
}

pub fn workouts(
    client: &ApiClient,
    page: HealthHistoryPageOptions,
    start: Option<String>,
    end: Option<String>,
) -> Result<(), CliError> {
    read_history(
        client,
        "workouts",
        vec![("start", start), ("end", end)],
        page,
    )
}

pub fn measurements(
    client: &ApiClient,
    page: HealthHistoryPageOptions,
    start: Option<String>,
    end: Option<String>,
    record_type: Option<MeasurementRecordType>,
) -> Result<(), CliError> {
    read_history(
        client,
        "measurements",
        vec![
            ("start", start),
            ("end", end),
            (
                "recordType",
                record_type.map(|record_type| record_type.api_value().to_string()),
            ),
        ],
        page,
    )
}

pub fn overnight_vitals(
    client: &ApiClient,
    page: HealthHistoryPageOptions,
    start: Option<String>,
    end: Option<String>,
) -> Result<(), CliError> {
    read_history(
        client,
        "overnight-vitals",
        vec![("start", start), ("end", end)],
        page,
    )
}

fn read_history(
    client: &ApiClient,
    endpoint: &str,
    filters: Vec<(&str, Option<String>)>,
    page: HealthHistoryPageOptions,
) -> Result<(), CliError> {
    let mut cursor = page.cursor.clone();
    let mut seen_cursors: HashSet<String> = cursor.iter().cloned().collect();
    let mut combined_items = Vec::new();
    let mut first_page: Option<Map<String, Value>> = None;

    loop {
        let path = history_page_path(endpoint, &filters, &page, cursor.as_deref());
        let data: Value = extract_data(client.get(&path)?)?;
        let ValidatedPage {
            data: page_data,
            items,
            next_cursor,
        } = validate_page(data)?;

        if !page.all {
            print_success(&Value::Object(page_data));
            return Ok(());
        }

        combined_items.extend(items);
        if first_page.is_none() {
            first_page = Some(page_data);
        }

        match next_cursor {
            None => {
                let mut output =
                    first_page.ok_or_else(|| malformed_page("response did not contain a page"))?;
                output.insert("items".to_string(), Value::Array(combined_items));
                output.insert("nextCursor".to_string(), Value::Null);
                print_success(&Value::Object(output));
                return Ok(());
            }
            Some(next) => {
                if !seen_cursors.insert(next.clone()) {
                    return Err(CliError::Deserialize(format!(
                        "repeated cursor in history pagination: {next}"
                    )));
                }
                cursor = Some(next);
            }
        }
    }
}

fn history_page_path(
    endpoint: &str,
    filters: &[(&str, Option<String>)],
    page: &HealthHistoryPageOptions,
    cursor: Option<&str>,
) -> String {
    let mut params = filters.to_vec();
    params.push(("limit", page.limit.map(|limit| limit.to_string())));
    params.push(("cursor", cursor.map(ToOwned::to_owned)));
    with_query(&format!("{HISTORY_PATH}/{endpoint}"), &params)
}

#[derive(Debug)]
struct ValidatedPage {
    data: Map<String, Value>,
    items: Vec<Value>,
    next_cursor: Option<String>,
}

fn validate_page(data: Value) -> Result<ValidatedPage, CliError> {
    let Value::Object(page) = data else {
        return Err(malformed_page("data must be an object"));
    };

    let items = page
        .get("items")
        .and_then(Value::as_array)
        .cloned()
        .ok_or_else(|| malformed_page("items must be an array"))?;
    if !items.iter().all(Value::is_object) {
        return Err(malformed_page("items must contain objects"));
    }

    let next_cursor = match page.get("nextCursor") {
        Some(Value::Null) => None,
        Some(Value::String(cursor)) => Some(cursor.clone()),
        Some(_) => return Err(malformed_page("nextCursor must be a string or null")),
        None => return Err(malformed_page("nextCursor is missing")),
    };

    Ok(ValidatedPage {
        data: page,
        items,
        next_cursor,
    })
}

fn malformed_page(detail: &str) -> CliError {
    CliError::Deserialize(format!("malformed history page: {detail}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn history_page_path_reuses_filters_and_encodes_cursor() {
        let page = HealthHistoryPageOptions {
            limit: Some(50),
            cursor: None,
            all: true,
        };
        assert_eq!(
            history_page_path(
                "daily-movement",
                &[
                    ("start", Some("2026-03-01".to_string())),
                    ("end", Some("2026-03-08".to_string())),
                ],
                &page,
                Some("next/page?x=+1&y=100%"),
            ),
            "/health-sync/history/v1/daily-movement?start=2026-03-01&end=2026-03-08&limit=50&cursor=next%2Fpage%3Fx%3D%2B1%26y%3D100%25"
        );
    }

    #[test]
    fn validate_page_preserves_extra_fields_and_rejects_malformed_shapes() {
        let data = serde_json::json!({
            "items": [{"id": "one", "nullable": null, "extra": true}],
            "nextCursor": "cursor-2",
            "pageExtra": {"kept": true}
        });
        let page = validate_page(data.clone()).unwrap();
        assert_eq!(Value::Object(page.data), data);
        assert_eq!(page.items.len(), 1);
        assert_eq!(page.items[0]["nullable"], Value::Null);
        assert_eq!(page.next_cursor.as_deref(), Some("cursor-2"));

        for malformed in [
            Value::Null,
            serde_json::json!({"items": []}),
            serde_json::json!({"items": null, "nextCursor": null}),
            serde_json::json!({"items": [null], "nextCursor": null}),
            serde_json::json!({"items": [], "nextCursor": false}),
        ] {
            let error = validate_page(malformed).unwrap_err();
            assert!(error.to_string().contains("malformed history page"));
        }
    }
}
