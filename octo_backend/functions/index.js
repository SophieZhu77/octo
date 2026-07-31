const { onSchedule } = require("firebase-functions/v2/scheduler");
const { onRequest } = require("firebase-functions/v2/https");
const { initializeApp } = require("firebase-admin/app");
const { getDatabase } = require("firebase-admin/database");
const { getMessaging } = require("firebase-admin/messaging");
const logger = require("firebase-functions/logger");

initializeApp();
const db = getDatabase();

const SETTINGS_PATH = "octo_settings/config";
const TOKEN_PATH = "octo_device/push_token";
const BRIEFING_STATE_PATH = "octo_device/briefing_state";

function isQuietHours(dndEnabled, dndStart, dndEnd, now) {
  if (!dndEnabled) return false;
  const [startH, startM] = (dndStart || "22:00").split(":").map(Number);
  const [endH, endM] = (dndEnd || "07:00").split(":").map(Number);
  const startMinutes = startH * 60 + startM;
  const endMinutes = endH * 60 + endM;
  const nowMinutes = now.getHours() * 60 + now.getMinutes();

  if (startMinutes === endMinutes) return false;
  if (startMinutes < endMinutes) {
    return nowMinutes >= startMinutes && nowMinutes < endMinutes;
  }
  return nowMinutes >= startMinutes || nowMinutes < endMinutes;
}

async function getCurrentConditions(place) {
  if (!place || !place.trim()) return null;
  try {
    const geoRes = await fetch(
      `https://geocoding-api.open-meteo.com/v1/search?name=${encodeURIComponent(place)}&count=1`
    );
    const geoData = await geoRes.json();
    const result = geoData.results && geoData.results[0];
    if (!result) return null;

    const forecastRes = await fetch(
      `https://api.open-meteo.com/v1/forecast?latitude=${result.latitude}&longitude=${result.longitude}` +
        `&current=temperature_2m,weather_code&temperature_unit=fahrenheit&timezone=auto`
    );
    const forecastData = await forecastRes.json();
    const current = forecastData.current;
    if (!current || current.temperature_2m == null) return null;

    const codeDescriptions = {
      0: "clear skies", 1: "mostly clear", 2: "partly cloudy", 3: "overcast",
      45: "foggy", 48: "foggy", 51: "light drizzle", 53: "drizzle", 55: "heavy drizzle",
      61: "light rain", 63: "rain", 65: "heavy rain", 71: "light snow", 73: "snow",
      75: "heavy snow", 80: "rain showers", 81: "rain showers", 82: "heavy rain showers",
      95: "thunderstorms",
    };
    const desc = codeDescriptions[current.weather_code] || "mixed conditions";
    return `${Math.round(current.temperature_2m)}°F and ${desc}`;
  } catch (e) {
    logger.warn("Weather lookup failed", e);
    return null;
  }
}

async function sendPush(title, body) {
  const tokenSnap = await db.ref(TOKEN_PATH).get();
  const token = tokenSnap.val()?.token;
  if (!token) {
    logger.warn("No FCM token registered - skipping push.");
    return;
  }
  await getMessaging().send({
    token,
    notification: { title, body },
  });
}

exports.checkBriefing = onSchedule("every 1 minutes", async () => {
  const settingsSnap = await db.ref(SETTINGS_PATH).get();
  const settings = settingsSnap.val();
  if (!settings || !settings.briefingEnabled) return;

  const now = new Date();
  const [briefHour, briefMinute] = (settings.briefingTime || "08:00").split(":").map(Number);
  const withinWindow = now.getHours() === briefHour && now.getMinutes() === briefMinute;
  if (!withinWindow) return;

  if (isQuietHours(settings.dndEnabled, settings.dndStart, settings.dndEnd, now)) {
    logger.info("Briefing time hit but inside DND window - skipping.");
    return;
  }

  const todayKey = now.toISOString().slice(0, 10);
  const stateSnap = await db.ref(BRIEFING_STATE_PATH).get();
  if (stateSnap.val()?.lastSentDate === todayKey) return;

  let body = "Here's your morning briefing.";
  if (settings.weatherLocation) {
    const weather = await getCurrentConditions(settings.weatherLocation);
    if (weather) body = `It's ${weather} right now. ${body}`;
  }

  await sendPush("Octo — Morning Briefing", body);
  await db.ref(BRIEFING_STATE_PATH).set({ lastSentDate: todayKey });
  logger.info("Briefing push sent.");
});

exports.notifyEvent = onRequest(async (req, res) => {
  const title = req.body?.title || "Octo";
  const body = req.body?.body || "";
  if (!body) {
    res.status(400).send("Missing 'body' in request.");
    return;
  }
  await sendPush(title, body);
  res.status(200).send("sent");
});
