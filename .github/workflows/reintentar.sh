#!/usr/bin/env bash
# =============================================================================
#  Intenta crear la instancia ARM gratuita de Oracle (VM.Standard.A1.Flex)
#  durante MAX_MINUTOS, reintentando cada ESPERA_SEG segundos.
#  Lo ejecuta GitHub Actions (ver .github/workflows/oracle-reintento.yml).
#
#  Nota: el repositorio es público, así que este script NO imprime
#  identificadores (OCIDs) ni la IP del servidor en los logs.
# =============================================================================
set -uo pipefail

NOMBRE="${NOMBRE:-mi-demo}"
OCPUS="${OCPUS:-1}"
MEMORIA_GB="${MEMORIA_GB:-6}"
DISCO_GB="${DISCO_GB:-50}"
ESPERA_SEG="${ESPERA_SEG:-60}"
MAX_MINUTOS="${MAX_MINUTOS:-28}"
LLAVE_PUB="${LLAVE_PUB:-$HOME/oracle_demo.pub}"
COMPARTMENT="${OCI_TENANCY:-}"

salida() {   # guarda un valor para los siguientes pasos del workflow
    if [ -n "${GITHUB_OUTPUT:-}" ]; then echo "$1" >> "$GITHUB_OUTPUT"; fi
}
resumen() {  # escribe en el resumen visible de la ejecución
    if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then echo "$1" >> "$GITHUB_STEP_SUMMARY"; fi
}

if [ -z "$COMPARTMENT" ]; then
    echo "ERROR: falta el secret OCI_TENANCY_OCID."
    exit 1
fi
if [ ! -s "$LLAVE_PUB" ]; then
    echo "ERROR: falta el secret SSH_PUBLIC_KEY."
    exit 1
fi

echo ">> Verificando acceso a Oracle..."
AD=$(oci iam availability-domain list --compartment-id "$COMPARTMENT" \
     --query 'data[0].name' --raw-output 2>/tmp/oci_error.txt)
if [ -z "$AD" ] || [ "$AD" = "null" ]; then
    echo "ERROR: no se pudo conectar a Oracle. Revisa los secrets (OCIDs, fingerprint y llave privada)."
    head -c 600 /tmp/oci_error.txt; echo
    exit 1
fi
echo "   OK"

echo ">> Buscando imagen Ubuntu 24.04 para ARM..."
IMAGEN=$(oci compute image list --compartment-id "$COMPARTMENT" \
    --operating-system "Canonical Ubuntu" --operating-system-version "24.04" \
    --shape "VM.Standard.A1.Flex" --sort-by TIMECREATED --sort-order DESC --all 2>/dev/null \
    | jq -r '[.data[]? | select(."display-name" | test("Minimal") | not)][0].id // empty')
if [ -z "$IMAGEN" ]; then
    echo "ERROR: no se encontró la imagen de Ubuntu 24.04 para ARM."
    exit 1
fi
echo "   OK"

echo ">> Buscando subred pública..."
SUBNETS_JSON=$(oci network subnet list --compartment-id "$COMPARTMENT" --all 2>/dev/null)
[ -z "$SUBNETS_JSON" ] && SUBNETS_JSON='{"data":[]}'
SUBNET=$(echo "$SUBNETS_JSON" \
    | jq -r '[.data[]? | select(."prohibit-public-ip-on-vnic" == false)][0].id // empty')
if [ -z "$SUBNET" ]; then
    echo "ERROR: no hay subred pública. Créala en la consola:"
    echo "Networking -> Virtual cloud networks -> Start VCN Wizard -> Create VCN with Internet Connectivity"
    exit 1
fi
echo "   OK"

# ¿Ya existe? (evita duplicados)
EXISTE=$(oci compute instance list --compartment-id "$COMPARTMENT" \
    --display-name "$NOMBRE" --all 2>/dev/null \
    | jq -r '[.data[]? | select(."lifecycle-state" != "TERMINATED")] | length')
if [ "${EXISTE:-0}" -gt 0 ]; then
    echo ">> Ya existe una instancia llamada '$NOMBRE'. No se crea otra."
    salida "creada=true"
    resumen "### ✅ La instancia '$NOMBRE' ya existe en Oracle"
    exit 0
fi

echo ""
echo ">> Intentando crear '$NOMBRE' ($OCPUS OCPU / $MEMORIA_GB GB) cada $ESPERA_SEG s durante $MAX_MINUTOS min."

FIN=$((SECONDS + MAX_MINUTOS * 60))
INTENTO=0
while [ "$SECONDS" -lt "$FIN" ]; do
    INTENTO=$((INTENTO + 1))
    printf "[%s] Intento %d... " "$(date -u '+%H:%M:%S UTC')" "$INTENTO"

    oci compute instance launch \
        --compartment-id "$COMPARTMENT" \
        --availability-domain "$AD" \
        --shape "VM.Standard.A1.Flex" \
        --shape-config "{\"ocpus\": $OCPUS, \"memoryInGBs\": $MEMORIA_GB}" \
        --image-id "$IMAGEN" \
        --subnet-id "$SUBNET" \
        --assign-public-ip true \
        --boot-volume-size-in-gbs "$DISCO_GB" \
        --display-name "$NOMBRE" \
        --ssh-authorized-keys-file "$LLAVE_PUB" > /dev/null 2>/tmp/oci_error.txt
    CODIGO=$?
    ERROR=$(cat /tmp/oci_error.txt)

    if [ $CODIGO -eq 0 ]; then
        echo "¡CREADA!"
        salida "creada=true"
        resumen "### ✅ ¡Servidor '$NOMBRE' creado en Oracle!"
        resumen "Entra a la consola de Oracle → Compute → Instances para ver la IP pública."
        exit 0
    elif echo "$ERROR" | grep -qiE "capacity|InternalError"; then
        echo "sin capacidad"
        sleep "$ESPERA_SEG"
    elif echo "$ERROR" | grep -qi "TooManyRequests"; then
        echo "demasiadas peticiones, espero más"
        sleep $((ESPERA_SEG * 2))
    elif echo "$ERROR" | grep -qi "LimitExceeded"; then
        echo "límite de la cuenta alcanzado"
        echo "Revisa si ya tienes otra instancia ARM usando los recursos gratuitos."
        echo "$ERROR" | head -c 800; echo
        exit 1
    else
        echo "ERROR inesperado:"
        echo "$ERROR" | head -c 800; echo
        exit 1
    fi
done

echo ">> Sin capacidad en esta ronda ($INTENTO intentos). La siguiente ejecución programada lo vuelve a intentar."
resumen "Sin capacidad en esta ronda ($INTENTO intentos). Se reintentará automáticamente."
exit 0
